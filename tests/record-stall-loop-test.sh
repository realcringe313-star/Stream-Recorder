#!/usr/bin/env bash
# C4/C5 regression: stall watchdog + segment loop contract.
#  1. A method that writes then hangs is stall-killed (~RECORD_STALL_SEC),
#     partial preserved, status 124, next method can fall through.
#  2. A method that never writes is startup-stall-killed, not held all night.
#  3. Remaining-budget: method receives only remaining MAX_RECORD_DURATION.
#  4. Contract: no MAX_RECORD_ATTEMPTS cap, loop until ended/budget with
#     segment + consecutive-failure caps, VOD rescue ended-only + total bound,
#     yt-dlp socket/fragment timeouts on recording calls.
set -uo pipefail
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$TEST_DIR/.." && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
ok(){ echo "  PASS: $1"; PASS=$((PASS+1)); }
bad(){ echo "  FAIL: $1"; FAIL=$((FAIL+1)); }

export RECORD_DIR="$WORK/record" SEGMENTS_DIR="$WORK/record/segments"
export MAX_RECORD_DURATION=60 MIN_FILE_SIZE_KB=1 METHOD_RETRY_DELAY=0
export RECORD_STALL_SEC=2 RECORD_STALL_STARTUP_SEC=2 RECORD_STALL_POLL_SEC=1 RECORD_STALL_KILL_GRACE_SEC=2
mkdir -p "$SEGMENTS_DIR" "$RECORD_DIR/method_logs"
# shellcheck disable=SC1091
source "$REPO/scripts/record-stream.sh" >/dev/null 2>&1
# config.env may reset; force test values after sourcing
export RECORD_STALL_SEC=2 RECORD_STALL_STARTUP_SEC=2 RECORD_STALL_POLL_SEC=1 RECORD_STALL_KILL_GRACE_SEC=2
is_stream_still_live(){ return 0; }  # stream LIVE during stall tests

fake_hang_after_write(){ printf 'partial-bytes' > "$2"; sleep 30; }
fake_never_writes(){ sleep 30; }
fake_ok(){ printf 'next-method-ran' > "$2"; return 0; }
fake_echo_budget(){ printf '%s' "${MAX_RECORD_DURATION:-}" > "$2"; return 0; }

# 1 stall kill + partial preserved + fallthrough
RECORD_DEADLINE_EPOCH=$(( $(date +%s) + 60 )); export RECORD_DEADLINE_EPOCH
t0=$(date +%s)
_run_method_supervised fake_hang_after_write "T: hang" "https://youtu.be/x" "$SEGMENTS_DIR/segment_001.mp4" "$RECORD_DIR/method_logs/t.log" >/dev/null 2>&1
rc=$?; elapsed=$(( $(date +%s) - t0 ))
[[ "$rc" == "124" ]] && ok "hung method stall-killed rc=124" || bad "rc=$rc"
(( elapsed < 15 )) && ok "stall kill fast (${elapsed}s, not 30s hang)" || bad "elapsed=${elapsed}s"
[[ -s "$SEGMENTS_DIR/segment_001.mp4" ]] && ok "partial preserved after stall kill" || bad "partial lost"
_run_method_supervised fake_ok "T: next" "https://youtu.be/x" "$SEGMENTS_DIR/segment_002.mp4" "$RECORD_DIR/method_logs/t2.log" >/dev/null 2>&1 \
  && ok "fallthrough to next method works" || bad "fallthrough failed"

# 2 startup stall
t0=$(date +%s)
_run_method_supervised fake_never_writes "T: silent" "https://youtu.be/x" "$SEGMENTS_DIR/segment_003.mp4" "$RECORD_DIR/method_logs/t3.log" >/dev/null 2>&1
rc=$?; elapsed=$(( $(date +%s) - t0 ))
[[ "$rc" == "124" && "$elapsed" -lt 15 ]] && ok "never-writes method startup-killed (${elapsed}s)" || bad "rc=$rc elapsed=${elapsed}s"

# 3 remaining budget only
RECORD_DEADLINE_EPOCH=$(( $(date +%s) + 7 )); export RECORD_DEADLINE_EPOCH
_run_method_supervised fake_echo_budget "T: budget" "https://youtu.be/x" "$SEGMENTS_DIR/segment_004.mp4" "$RECORD_DIR/method_logs/t4.log" >/dev/null 2>&1
got=$(cat "$SEGMENTS_DIR/segment_004.mp4" 2>/dev/null || echo "")
[[ "$got" =~ ^[0-9]+$ ]] && (( got <= 7 && got >= 1 )) && ok "method got remaining budget only (${got}s <= 7s)" || bad "budget passed=$got"
RECORD_DEADLINE_EPOCH=$(( $(date +%s) - 1 )); export RECORD_DEADLINE_EPOCH
_run_method_supervised fake_ok "T: spent" "https://youtu.be/x" "$SEGMENTS_DIR/segment_005.mp4" "$RECORD_DIR/method_logs/t5.log" >/dev/null 2>&1
[[ "$?" == "124" && ! -f "$SEGMENTS_DIR/segment_005.mp4" ]] && ok "budget spent: method not started" || bad "spent-budget method ran"

# 4 contracts
grep -q 'MAX_RECORD_ATTEMPTS' "$REPO/scripts/record-stream.sh" "$REPO/scripts/config.env" \
  && bad "MAX_RECORD_ATTEMPTS cap still present" || ok "MAX_RECORD_ATTEMPTS cap removed"
grep -q 'MAX_RECORD_SEGMENTS:-50' "$REPO/scripts/record-stream.sh" \
  && grep -q 'MAX_CONSECUTIVE_RECORD_FAILURES' "$REPO/scripts/record-stream.sh" \
  && grep -q 'cooling down' "$REPO/scripts/record-stream.sh" \
  && ok "segment cap + consecutive-failure cooldown loop" || bad "loop contract missing"
grep -q 'vod_rescue_aborted_live=true' "$REPO/scripts/record-stream.sh" \
  && grep -q 'VOD_RESCUE_TIMEOUT_SEC' "$REPO/scripts/record-stream.sh" \
  && ! grep -q 'timeout 1800 yt-dlp' "$REPO/scripts/record-stream.sh" \
  && ok "VOD rescue ended-only + one total bound" || bad "VOD rescue contract missing"
n=$(grep -c -- '--fragment-retries' "$REPO/scripts/record-stream.sh")
(( n >= 13 )) && ok "yt-dlp socket/fragment timeouts on $n calls" || bad "only $n yt-dlp timeout calls"
grep -q 'RECORD_STALL_SEC:-120' "$REPO/scripts/record-stream.sh" \
  && ok "default stall window 120s" || bad "stall default missing"

echo "record-stall-loop: $PASS passed, $FAIL failed"
(( FAIL == 0 ))
