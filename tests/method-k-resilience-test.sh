#!/usr/bin/env bash
# Regression test for 2026-12-13 A7CugxL9mzk incident (18m52s truncation):
#   1. _record_k_continuous does NOT stop after 1 part on HTTP is_stream_still_live
#      false-negatives; it probes browser_mint_session and continues until
#      browser confirms is_live=false.
#   2. When lossless concat (-c copy) fails on multi-part captures, it falls back
#      to re-encode concat (-c:v libx264) instead of discarding parts.
#   3. _chat_is_actively_growing requires a live chat PID + fresh file mtime.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"

FAILURES=0
ok()  { echo "  ✅ $1"; }
bad() { echo "  ❌ $1"; FAILURES=$((FAILURES + 1)); }

command -v jq >/dev/null 2>&1 || { echo "  ⏭  jq missing, skipping"; exit 0; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/rec/segments" "$WORK/browser"

export PATH="$WORK/bin:$PATH"
export RECORD_DIR="$WORK/rec"
export SEGMENTS_DIR="$WORK/rec/segments"
export BROWSER_SESSION_DIR="$WORK/browser"
export BROWSER_MODE=cdp
export BROWSER_ASSIST=auto
export CUSTOM_DURATION_MODE=false
export MAX_RECORD_DURATION=120
export METHOD_RETRY_DELAY=0

export STATE_DIR="$WORK/state"
mkdir -p "$STATE_DIR"
echo 0 > "$STATE_DIR/mint_calls"

cat > "$WORK/bin/ffmpeg" <<'EOF'
#!/usr/bin/env bash
out="${*: -1}"
if [[ "$*" == *"-f concat"* && "$*" == *"-c copy"* ]]; then
    echo "copy concat simulated mismatch" >&2
    exit 1
fi
if [[ "$*" == *"-f concat"* && "$*" == *"libx264"* ]]; then
    printf 'reencoded-stitched-mp4' > "$out"
    exit 0
fi
printf 'valid-part-bytes' > "$out"
exit 0
EOF

cat > "$WORK/bin/curl" <<'EOF'
#!/usr/bin/env bash
# Simulate WARP bot-wall HTTP failure on all curl liveness probes
exit 1
EOF

cat > "$WORK/bin/yt-dlp" <<'EOF'
#!/usr/bin/env bash
# Simulate WARP bot-wall failure on yt-dlp dump-json
exit 1
EOF

chmod +x "$WORK/bin/ffmpeg" "$WORK/bin/curl" "$WORK/bin/yt-dlp"

# shellcheck disable=SC1091
source "$ROOT/scripts/utils.sh" >/dev/null 2>&1
# shellcheck disable=SC1091
source "$ROOT/scripts/record-stream.sh" >/dev/null 2>&1

# Stub test doubles after sourcing record-stream.sh
is_valid_video() {
    [[ -s "${1:-}" ]]
}

is_stream_still_live() {
    # Always false-negative (like WARP LOGIN_REQUIRED)
    return 1
}

browser_mint_session() {
    local count
    count=$(cat "$STATE_DIR/mint_calls")
    count=$(( count + 1 ))
    echo "$count" > "$STATE_DIR/mint_calls"
    # Call 1 (initial) -> live; Call 2 (reconnect after part 1) -> live; Call 3 -> ended
    local live=true
    (( count >= 3 )) && live=false
    cat > "$BROWSER_SESSION_DIR/stream.json" <<JSON
{"ok":true,"blocked":false,"video_id":"TESTVID1234","is_live":${live},"hls_manifest_url":"https://example.invalid/live.m3u8","user_agent":"UA"}
JSON
    export BROWSER_STREAM_JSON="$BROWSER_SESSION_DIR/stream.json"
    export BROWSER_UA="UA"
    return 0
}

echo "── 1: Method K survives HTTP liveness false-negatives and stitches re-encoded fallback ──"
OUT_MP4="$WORK/rec/final.mp4"
if record_method_k "https://www.youtube.com/watch?v=TESTVID1234" "$OUT_MP4" >"$WORK/k.log" 2>&1; then
    ok "record_method_k succeeded across multi-part capture"
else
    bad "record_method_k failed (rc=$?)"
fi

MINTS=$(cat "$STATE_DIR/mint_calls")
[[ "$MINTS" -eq 3 ]] && ok "probed browser 3 times (initial + part 2 live + confirmed ended)" || bad "expected 3 browser calls, got $MINTS"
[[ "$(cat "$OUT_MP4" 2>/dev/null || true)" == "reencoded-stitched-mp4" ]] \
    && ok "fell back to re-encode concat instead of discarding parts" \
    || bad "unexpected final output: $(cat "$OUT_MP4" 2>/dev/null || echo missing)"

echo "── 2: _chat_is_actively_growing requires live PID + fresh file ──"
sleep 60 &
BG_PID=$!
printf '{"t":1,"a":"u","m":"hi"}\n' > "$WORK/rec/chat.raw.jsonl"
if _chat_is_actively_growing "$WORK/rec/chat.raw.jsonl" "$WORK/rec/chat.raw.json" "$BG_PID" 120; then
    ok "active chat detected with running PID and fresh jsonl"
else
    bad "active chat check failed when PID+file were fresh"
fi
kill "$BG_PID" 2>/dev/null || true
wait "$BG_PID" 2>/dev/null || true
if ! _chat_is_actively_growing "$WORK/rec/chat.raw.jsonl" "$WORK/rec/chat.raw.json" "$BG_PID" 120; then
    ok "exited chat PID rejects stale chat file"
else
    bad "dead PID erroneously reported active chat"
fi

echo
if (( FAILURES > 0 )); then
    echo "RESULT: ❌ ${FAILURES} failure(s)"
    exit 1
fi
echo "RESULT: ✅ Method K resilience & liveness guards pass"
