#!/usr/bin/env bash
# Regression test: REAL VOD capture in parallel while live (--live-from-start),
# track salvage when the merge dies at privating, and post-stream grab as
# second chance. The VOD backup must be YouTube's own VOD, never a copy of
# the live recording (owner decision 2026-12-26).
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"

FAILURES=0
ok()  { echo "  ✅ $1"; }
bad() { echo "  ❌ $1"; FAILURES=$((FAILURES + 1)); }

FIX="$(mktemp -d)"
trap 'rm -rf "$FIX"' EXIT
mkdir -p "$FIX/bin"
export PATH="$FIX/bin:$PATH"
export VOD_MIN_BYTES=10
export COOKIE_STATUS=""
export PUBLIC_STREAM_ONLY=false
export MOCK_MODE_FILE="$FIX/mode"
export MOCK_ARGS_LOG="$FIX/yt-dlp-args.log"
export MOCK_COUNT_FILE="$FIX/count"
export MOCK_FIX="$FIX"
export VOD_RACE_POLL_SEC=1
export VOD_RACE_DECIDE_SEC=15
export VOD_RACE_WIN_BYTES=10
echo success > "$MOCK_MODE_FILE"
echo 0 > "$MOCK_COUNT_FILE"
: > "$MOCK_ARGS_LOG"

# Fake yt-dlp: behaviour from $MOCK_MODE_FILE.
#   success    -> write a valid file at the -o target
#   fail-first -> first call fails, later calls succeed
#   salvage    -> leave separate video/audio tracks, exit 1 (merge died)
#   fail       -> always exit 1
cat > "$FIX/bin/yt-dlp" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$MOCK_ARGS_LOG"
mode="$(cat "$MOCK_MODE_FILE")"
count=$(( $(cat "$MOCK_COUNT_FILE") + 1 ))
echo "$count" > "$MOCK_COUNT_FILE"
out=""
prev=""
for a in "$@"; do
  [[ "$prev" == "-o" ]] && out="$a"
  prev="$a"
done
client=""
for a in "$@"; do
  case "$a" in *player_client=*) client="${a##*player_client=}" ;; esac
done
case "$mode" in
  race)
    if [[ "$client" == "tv_downgraded" ]]; then
      printf 'real-vod-bytes-0123456789' > "$out"
      exit 0
    fi
    echo $$ > "$MOCK_FIX/loser-$client.pid"
    sleep 60
    exit 1 ;;
  success)
    printf 'real-vod-bytes-0123456789' > "$out"
    exit 0 ;;
  fail-first)
    if (( count == 1 )); then exit 1; fi
    printf 'real-vod-bytes-0123456789' > "$out"
    exit 0 ;;
  salvage)
    printf 'video-track-bytes-0123456789' > "${out%.mp4}.f137.mp4"
    printf 'audio-track-bytes-0123456789' > "${out%.mp4}.f140.m4a"
    exit 1 ;;
  *)
    exit 1 ;;
esac
EOF
chmod +x "$FIX/bin/yt-dlp"

# Fake ffprobe: duration queries -> 3600; codec_type -> by filename.
cat > "$FIX/bin/ffprobe" <<'EOF'
#!/usr/bin/env bash
args="$*"
if [[ "$args" == *"format=duration"* ]]; then
  echo "3600.0"
elif [[ "$args" == *"complete"* ]]; then
  printf 'video\naudio\n'
elif [[ "$args" == *"f140"* ]]; then
  echo "audio"
elif [[ "$args" == *"codec_type"* ]]; then
  echo "video"
fi
exit 0
EOF
chmod +x "$FIX/bin/ffprobe"

# Fake ffmpeg: create the output file (last argument).
cat > "$FIX/bin/ffmpeg" <<'EOF'
#!/usr/bin/env bash
for last; do :; done
printf 'salvaged-vod-bytes-0123456789' > "$last"
exit 0
EOF
chmod +x "$FIX/bin/ffmpeg"

# shellcheck disable=SC1091
source "$ROOT/scripts/vod-mega-backup.sh" >/dev/null 2>&1

echo "── 1: live-from-start success ──"
echo success > "$MOCK_MODE_FILE"; echo 0 > "$MOCK_COUNT_FILE"; : > "$MOCK_ARGS_LOG"
if grab_vod_live_from_start "https://www.youtube.com/watch?v=TESTVID1234" "$FIX/vod1.mp4" >/dev/null 2>&1 \
   && vod_file_valid "$FIX/vod1.mp4"; then
    ok "parallel live-from-start capture saved a valid real VOD"
else
    bad "live-from-start capture failed"
fi
grep -q -- "--live-from-start" "$MOCK_ARGS_LOG" \
    && ok "yt-dlp called with --live-from-start" \
    || bad "--live-from-start missing from yt-dlp args"
[[ "${VOD_GRAB_METHOD:-}" == live-from-start* ]] \
    && ok "method labelled live-from-start (${VOD_GRAB_METHOD})" \
    || bad "method label wrong: '${VOD_GRAB_METHOD:-}'"

echo "── 2: first client fails, next client succeeds while still live ──"
echo fail-first > "$MOCK_MODE_FILE"; echo 0 > "$MOCK_COUNT_FILE"
if grab_vod_live_from_start "https://www.youtube.com/watch?v=TESTVID1234" "$FIX/vod2.mp4" >/dev/null 2>&1 \
   && vod_file_valid "$FIX/vod2.mp4"; then
    ok "fell through to next client and saved the VOD"
else
    bad "client fallthrough failed"
fi

echo "── 3: merge dies at privating -> tracks salvaged ──"
echo salvage > "$MOCK_MODE_FILE"; echo 0 > "$MOCK_COUNT_FILE"
if grab_vod_live_from_start "https://www.youtube.com/watch?v=TESTVID1234" "$FIX/vod3.mp4" >/dev/null 2>&1 \
   && vod_file_valid "$FIX/vod3.mp4"; then
    ok "separate tracks salvaged into a valid VOD"
else
    bad "track salvage failed"
fi

echo "── 4: live capture fails -> post-stream grab is the second chance ──"
echo fail > "$MOCK_MODE_FILE"; echo 0 > "$MOCK_COUNT_FILE"; : > "$MOCK_ARGS_LOG"
if grab_vod_live_from_start "https://www.youtube.com/watch?v=TESTVID1234" "$FIX/vod4.mp4" >/dev/null 2>&1; then
    bad "live capture should have failed in fail mode"
else
    ok "live capture failed cleanly on all clients"
fi
echo success > "$MOCK_MODE_FILE"; : > "$MOCK_ARGS_LOG"
if grab_vod_fast "https://www.youtube.com/watch?v=TESTVID1234" "$FIX/vod4.mp4" >/dev/null 2>&1 \
   && vod_file_valid "$FIX/vod4.mp4"; then
    ok "post-stream grab saved the VOD as second chance"
else
    bad "post-stream grab failed"
fi
grep -q -- "--no-live-from-start" "$MOCK_ARGS_LOG" \
    && ok "post-stream grab uses --no-live-from-start" \
    || bad "--no-live-from-start missing from post-stream args"

echo "── 5: client race, first healthy progress wins, losers killed ──"
printf 'fake-cookies' > "$FIX/cookies.txt"
export COOKIE_STATUS="valid"
export COOKIES_FILE="$FIX/cookies.txt"
echo race > "$MOCK_MODE_FILE"; echo 0 > "$MOCK_COUNT_FILE"; : > "$MOCK_ARGS_LOG"
if grab_vod_live_from_start "https://www.youtube.com/watch?v=TESTVID1234" "$FIX/vod5.mp4" >/dev/null 2>&1 \
   && vod_file_valid "$FIX/vod5.mp4"; then
    ok "race winner saved the real VOD"
else
    bad "race failed"
fi
[[ "${VOD_GRAB_METHOD:-}" == *"tv_downgraded"* ]] \
    && ok "fastest healthy client won (${VOD_GRAB_METHOD})" \
    || bad "wrong race winner: '${VOD_GRAB_METHOD:-}'"
losers_dead=true
for pf in "$FIX"/loser-*.pid; do
    [[ -f "$pf" ]] || continue
    if kill -0 "$(cat "$pf")" 2>/dev/null; then losers_dead=false; fi
done
[[ "$losers_dead" == "true" ]] \
    && ok "losing clients were killed" \
    || bad "a losing client is still running"
export COOKIE_STATUS=""

echo "── 6: completeness verification ──"
printf 'complete-vod-bytes-0123456789' > "$FIX/complete.mp4"
[[ "$(vod_completeness "$FIX/complete.mp4" 3600)" == "ok" ]] \
    && ok "both streams + full duration = ok" \
    || bad "complete VOD not judged ok"
[[ "$(vod_completeness "$FIX/complete.mp4" 4000)" == "partial" ]] \
    && ok "duration short vs chat span = partial" \
    || bad "short VOD not judged partial"
[[ "$(vod_completeness "$FIX/vod1.mp4" 3600)" == "partial" ]] \
    && ok "missing audio stream = partial" \
    || bad "video-only VOD not judged partial"
[[ "$(vod_completeness "$FIX/nope.mp4" 3600)" == "invalid" ]] \
    && ok "missing file = invalid" \
    || bad "missing file not judged invalid"

echo "── 7: wiring + no recording-copy fallback ──"
launch_line=$(grep -n "grab_vod_live_from_start" "$ROOT/scripts/record-stream.sh" | head -1 | cut -d: -f1)
loop_line=$(grep -n "Pre-flight" "$ROOT/scripts/record-stream.sh" | head -1 | cut -d: -f1)
if [[ -n "$launch_line" && -n "$loop_line" ]] && (( launch_line < loop_line )); then
    ok "parallel VOD capture launches the second live is detected, before pre-flight (line $launch_line < $loop_line)"
else
    bad "parallel VOD launch not before pre-flight (launch=$launch_line loop=$loop_line)"
fi
if grep -q "RECORDING_RAW_FILE" "$ROOT/scripts/vod-mega-backup.sh"; then
    bad "vod-mega-backup.sh references the live recording (copy fallback must not exist)"
else
    ok "no recording-copy fallback in vod-mega-backup.sh"
fi
grep -q 'MEGA_AUTO_PROVISION: "false"' "$ROOT/.github/workflows/stream-recorder.yml" \
    && ok "VOD MEGA step never auto-creates accounts" \
    || bad "MEGA_AUTO_PROVISION=false missing from VOD step"

echo
if (( FAILURES > 0 )); then
    echo "❌ $FAILURES failure(s)"
    exit 1
fi
echo "✅ all vod-live-from-start tests passed"
