#!/usr/bin/env bash
# Regression test for chat-span partial detection, Discord ⚠️ PARTIAL flagging,
# and dedicated VOD-only MEGA rclone pool backup.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"

FAILURES=0
ok()  { echo "  ✅ $1"; }
bad() { echo "  ❌ $1"; FAILURES=$((FAILURES + 1)); }

command -v jq >/dev/null 2>&1 || { echo "  ⏭  jq missing, skipping"; exit 0; }

FIX="$(mktemp -d)"
trap 'rm -rf "$FIX"' EXIT
mkdir -p "$FIX/bin" "$FIX/run"
export PATH="$FIX/bin:$PATH"

cat > "$FIX/bin/ffprobe" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${MOCK_VIDEO_DUR:-1132}"
EOF
chmod +x "$FIX/bin/ffprobe"

cat > "$FIX/bin/curl" <<EOF
#!/usr/bin/env bash
prev=""
for a in "\$@"; do
  if [[ "\$prev" == "-d" ]]; then
    case "\$a" in
      @*) cp "\${a#@}" "$FIX/payload.json" 2>/dev/null || true ;;
    esac
  fi
  prev="\$a"
done
printf '%s' "201"
EOF
chmod +x "$FIX/bin/curl"

# Generate compact chat JSON matching A7CugxL9mzk (~38.9m span, 25 msgs)
python3 - "$FIX/chat.json" <<'PY'
import json, sys
msgs = [{"t": i * (2336.0 / 24), "a": f"@u{i}", "m": "msg"} for i in range(25)]
with open(sys.argv[1], "w", encoding="utf-8") as f:
    json.dump({"messages": msgs}, f)
PY
printf 'fake-video-bytes' > "$FIX/video.mp4"

# shellcheck disable=SC1091
source "$ROOT/scripts/vod-mega-backup.sh" >/dev/null 2>&1

echo "── 1: chat-span partial detection ──"
if MOCK_VIDEO_DUR=1132 check_partial_against_chat "$FIX/video.mp4" "$FIX/chat.json" ""; then
    ok "1132s video vs 2336s chat span flagged as PARTIAL"
else
    bad "failed to flag short 1132s video against 2336s chat span"
fi
[[ "${RECORD_IS_PARTIAL:-}" == "true" ]] && ok "RECORD_IS_PARTIAL=true" || bad "expected RECORD_IS_PARTIAL=true, got '${RECORD_IS_PARTIAL:-}'"
[[ "${RECORD_PARTIAL_REASON:-}" == *"00:18:52"* && "${RECORD_PARTIAL_REASON:-}" == *"00:38:56"* ]] \
    && ok "partial reason names video duration and live chat span" \
    || bad "unexpected RECORD_PARTIAL_REASON: '${RECORD_PARTIAL_REASON:-}'"

if ! MOCK_VIDEO_DUR=2350 check_partial_against_chat "$FIX/video.mp4" "$FIX/chat.json" ""; then
    ok "2350s full video vs 2336s chat span marked COMPLETE"
else
    bad "full video falsely flagged as partial"
fi
[[ "${RECORD_IS_PARTIAL:-}" == "false" ]] && ok "RECORD_IS_PARTIAL=false for full capture" || bad "expected false, got '${RECORD_IS_PARTIAL:-}'"

echo "── 2: Discord embed switches to ⚠️ PARTIAL and includes VOD-only MEGA links ──"
# shellcheck disable=SC1091
source "$ROOT/scripts/discord-notify.sh" >/dev/null 2>&1

export DISCORD_WEBHOOK_RECORDINGS="https://discord.invalid/api/webhooks/stub"
export AVATAR_URL=""
export STREAM_TITLE="Test Live Stream"
export STREAM_CHANNEL="The Muslim Lantern"
export STREAM_URL="https://www.youtube.com/watch?v=A7CugxL9mzk"
export STREAM_VIDEO_ID="A7CugxL9mzk"
export RECORD_DURATION_FMT="00:18:52"
export RECORD_SIZE_HUMAN="61.13 MB"
export RECORD_RESOLUTION="1920x1080"
export RECORD_PARTS="1"
export UPLOAD_SUCCESS_COUNT="6"
export UPLOAD_EXPECTED_COUNT="6"
export UPLOAD_ELAPSED_HUMAN="1m 10s"
export PROCESS_ELAPSED="2s"
export WARP_IP="104.28.233.73"
export ARCHIVE_LINKS="HD|https://archive.org/details/tml-test|tml-test"
export RECORD_IS_PARTIAL="true"
export RECORD_PARTIAL_REASON="Video 00:18:52 < live chat span 00:38:56 (missing ~00:20:04)"
export RECORD_CHAT_SPAN_FMT="00:38:56"
export VOD_MEGA_FILE_LINK="https://mega.nz/file/VODFILE123#KEY1"
export VOD_MEGA_FOLDER_LINK="https://mega.nz/folder/VODFOLDER#KEY2"
export VOD_RENTRY_URL="https://rentry.co/tml-vod-index"
export VOD_PASTEBIN_URL="https://pastebin.com/AbCdEf12"

rm -f "$FIX/payload.json"
(cd "$FIX/run" && notify_recording_complete >/dev/null 2>&1) || true

AUTHOR=$(jq -r '.embeds[0].author.name // ""' "$FIX/payload.json" 2>/dev/null || echo "")
COLOR=$(jq -r '.embeds[0].color // 0' "$FIX/payload.json" 2>/dev/null || echo 0)
VOD_FIELD=$(jq -r '[.embeds[0].fields[] | select(.name == " 📼 VOD-Only MEGA")][0].value // ""' "$FIX/payload.json" 2>/dev/null || echo "")
CHECK_FIELD=$(jq -r '[.embeds[0].fields[] | select(.name == " ⚠️ Capture Check")][0].value // ""' "$FIX/payload.json" 2>/dev/null || echo "")

[[ "$AUTHOR" == *"PARTIAL RECORDING"* && "$AUTHOR" != *"ARCHIVED SUCCESSFULLY"* ]] \
    && ok "Discord author switches to ⚠️ PARTIAL RECORDING" \
    || bad "unexpected Discord author: '$AUTHOR'"
[[ "$COLOR" == "16761095" ]] \
    && ok "Discord embed uses amber warning color" \
    || bad "expected amber color 16761095, got $COLOR"
[[ "$VOD_FIELD" == *"mega.nz/file/VODFILE123"* && "$VOD_FIELD" == *"mega.nz/folder/VODFOLDER"* && "$VOD_FIELD" == *"rentry.co/tml-vod-index"* && "$VOD_FIELD" == *"pastebin.com/AbCdEf12"* ]] \
    && ok "Discord embed includes VOD file, folder, Rentry, and Pastebin links" \
    || bad "VOD-Only MEGA field incomplete: '$VOD_FIELD'"
[[ "$CHECK_FIELD" == *"00:18:52"* && "$CHECK_FIELD" == *"00:38:56"* ]] \
    && ok "Discord embed includes Capture Check comparison" \
    || bad "Capture Check field wrong: '$CHECK_FIELD'"

echo
if (( FAILURES > 0 )); then
    echo "RESULT: ❌ ${FAILURES} failure(s)"
    exit 1
fi
echo "RESULT: ✅ partial chat check & VOD-only MEGA backup tests pass"
