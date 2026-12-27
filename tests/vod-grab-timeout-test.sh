#!/usr/bin/env bash
# VOD fast-grab total timeout: VOD_GRAB_TIMEOUT bounds ALL client attempts
# in one grab_vod_fast call (and, via VOD_GRAB_DEADLINE_EPOCH, several
# calls together), not each attempt. Slow rows must not stack.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

fail=0
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1 got [$2] want [$3]"; fail=1; fi; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
# Mock yt-dlp: every attempt sleeps 10s (would be 7 rows x timeout if the
# timeout were per-attempt). Log each attempt start.
cat > "$tmp/bin/yt-dlp" <<EOF
#!/usr/bin/env bash
echo attempt >> "$tmp/attempts.log"
sleep 10
EOF
chmod +x "$tmp/bin/yt-dlp"
export PATH="$tmp/bin:$PATH"
unset COOKIE_STATUS COOKIES_FILE VOD_GRAB_DEADLINE_EPOCH
export PUBLIC_STREAM_ONLY=true

# shellcheck disable=SC1091
source scripts/vod-mega-backup.sh

# 1) Total bound in one call: 3s budget, slow attempts -> done in ~3s,
#    only the first row gets to run.
: > "$tmp/attempts.log"
start=$(date +%s)
VOD_GRAB_TIMEOUT=3 grab_vod_fast "https://www.youtube.com/watch?v=test" "$tmp/out.mp4" >/dev/null 2>&1
rc=$?
elapsed=$(( $(date +%s) - start ))
check "grab fails when all attempts time out" "$rc" "1"
if (( elapsed < 6 )); then echo "ok: total bound held (${elapsed}s < 6s)"; else echo "FAIL: total bound elapsed ${elapsed}s"; fail=1; fi
attempts=$(wc -l < "$tmp/attempts.log")
check "only first row ran within budget" "$attempts" "1"

# 2) Shared deadline across calls (backup mode): deadline already spent
#    -> no attempt starts at all.
: > "$tmp/attempts.log"
start=$(date +%s)
VOD_GRAB_TIMEOUT=1800 VOD_GRAB_DEADLINE_EPOCH=$(( $(date +%s) - 1 )) \
    grab_vod_fast "https://www.youtube.com/watch?v=test" "$tmp/out.mp4" >/dev/null 2>&1
rc=$?
elapsed=$(( $(date +%s) - start ))
check "spent shared deadline fails fast" "$rc" "1"
if (( elapsed < 3 )); then echo "ok: shared deadline held (${elapsed}s)"; else echo "FAIL: shared deadline elapsed ${elapsed}s"; fail=1; fi
attempts=$(wc -l < "$tmp/attempts.log")
check "no attempt started after shared deadline" "$attempts" "0"

# 3) Fast success still works inside the budget (methods/order untouched).
cat > "$tmp/bin/yt-dlp" <<'EOF'
#!/usr/bin/env bash
out=""
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "-o" ]]; then out="$2"; shift 2; else shift; fi
done
head -c 6000000 /dev/zero > "$out"
EOF
chmod +x "$tmp/bin/yt-dlp"
VOD_GRAB_TIMEOUT=30 grab_vod_fast "https://www.youtube.com/watch?v=test" "$tmp/out.mp4" >/dev/null 2>&1
rc=$?
check "fast grab still succeeds" "$rc" "0"
check "first cookieless method wins" "$VOD_GRAB_METHOD" "Android VR (cookieless)"

exit "$fail"
