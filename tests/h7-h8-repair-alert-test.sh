#!/usr/bin/env bash
# H7/H8 regression: dead permanent mirrors repaired from surviving copies,
# stale mirror-health alerts, failure alerts ping with webhook retry and
# quota consumed only after delivery, auto-issue closes only on
# recorded+uploaded runs.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
FAILURES=0
ok()  { echo "  ✅ $1"; }
bad() { echo "  ❌ $1"; FAILURES=$((FAILURES+1)); }

FIX=$(mktemp -d)
trap 'rm -rf "$FIX"' EXIT
mkdir -p "$FIX/bin"

# ── curl stub: mode file drives status codes ────────────────────────────────
cat > "$FIX/bin/curl" <<EOF
#!/usr/bin/env bash
out=""; payload=""; url=""
while (( \$# > 0 )); do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    -d) payload="\${2#@}"; shift 2 ;;
    -w|-H|-F|--max-time) shift 2 ;;
    -*) shift ;;
    *) url="\$1"; shift ;;
  esac
done
echo "\$url" >> "$FIX/curl-urls.log"
[[ -n "\$payload" && -f "\$payload" ]] && cp "\$payload" "$FIX/last-payload.json"
mode=\$(cat "$FIX/curl-mode" 2>/dev/null || echo ok)
count=\$(cat "$FIX/curl-count" 2>/dev/null || echo 0); count=\$((count+1)); echo "\$count" > "$FIX/curl-count"
code=204
case "\$mode" in
  fail500) code=500 ;;
  flaky)   (( count < 2 )) && code=500 ;;
  dead404) [[ "\$url" == *alerts* ]] && code=404 ;;
  mega-dead) echo '[-9]'; exit 0 ;;
  mega-alive) echo '[{"s":12345}]'; exit 0 ;;
  mega-unknown) echo ''; exit 0 ;;
  archive-dead) [[ -n "\$out" ]] && echo '{}' > "\$out"; printf '404'; exit 0 ;;
  archive-alive) [[ -n "\$out" ]] && echo '{"files":[{"name":"x.mp4"}]}' > "\$out"; printf '200'; exit 0 ;;
  archive-nofile) [[ -n "\$out" ]] && echo '{"files":[{"name":"x.jpg"}]}' > "\$out"; printf '200'; exit 0 ;;
esac
[[ -n "\$out" ]] && echo '{"id":"123"}' > "\$out"
printf '%s' "\$code"
EOF
cat > "$FIX/bin/ffprobe" <<EOF
#!/usr/bin/env bash
dur=\$(cat "$FIX/ffprobe-duration" 2>/dev/null || echo 3600)
echo "{\\"format\\":{\\"duration\\":\\"\$dur\\"},\\"streams\\":[{\\"codec_type\\":\\"video\\"},{\\"codec_type\\":\\"audio\\"}]}"
EOF
chmod +x "$FIX/bin/curl" "$FIX/bin/ffprobe"
export PATH="$FIX/bin:$PATH"
export DISCORD_WEBHOOK_ATTEMPTS=2 DISCORD_WEBHOOK_RETRY_DELAY_SEC=0
export DISCORD_WEBHOOK_ALERTS="https://discord.invalid/alerts"
export DISCORD_WEBHOOK_REPORTS="https://discord.invalid/reports"
export DISCORD_WEBHOOK_URL="https://discord.invalid/default"
export GH_PAT="stub" GITHUB_REPOSITORY="example/repo"

# shellcheck disable=SC1091
source "$ROOT/scripts/discord-notify.sh"
# Alert-state persistence stub: capture writes, serve empty state.
github_api_read_content() { echo '{}'; }
github_api_write() { echo "$2" >> "$FIX/alert-writes.log"; return 0; }

echo "── H8: recording failure pings via alerts, quota after delivery ──"
echo ok > "$FIX/curl-mode"; echo 0 > "$FIX/curl-count"; : > "$FIX/curl-urls.log"; : > "$FIX/alert-writes.log"
STREAM_TITLE="T" STREAM_CHANNEL="C" STREAM_VIDEO_ID="" LOCAL_THUMBNAIL_PATH="" \
  notify_recording_failed "boom" "retry" >/dev/null 2>&1
grep -q 'discord.invalid/alerts' "$FIX/curl-urls.log" && ok "failure sent to alerts webhook" || bad "failure not sent to alerts"
jq -e '.content | startswith("@everyone")' "$FIX/last-payload.json" >/dev/null \
  && ok "@everyone ping in payload" || bad "no @everyone ping"
jq -e '.allowed_mentions.parse == ["everyone"]' "$FIX/last-payload.json" >/dev/null \
  && ok "allowed_mentions everyone" || bad "allowed_mentions missing"
grep -q '"count":1' "$FIX/alert-writes.log" && ok "quota consumed after delivery" || bad "quota not recorded after delivery"

echo "── H8: failed webhook does not burn quota; retry succeeds ──"
echo fail500 > "$FIX/curl-mode"; echo 0 > "$FIX/curl-count"; : > "$FIX/alert-writes.log"
if send_discord_webhook '{"embeds":[{"title":"X"}]}' alerts >/dev/null 2>&1; then
  bad "all-500 send reported success"
else
  ok "all-500 send fails"
fi
[[ ! -s "$FIX/alert-writes.log" ]] && ok "quota unspent after failed delivery" || bad "quota burned by failed delivery"
echo flaky > "$FIX/curl-mode"; echo 0 > "$FIX/curl-count"
send_discord_webhook '{"embeds":[{"title":"X"}]}' alerts >/dev/null 2>&1 \
  && ok "retry after 500 delivers" || bad "retry after 500 failed"
grep -q '"count":1' "$FIX/alert-writes.log" && ok "quota consumed once after retry delivery" || bad "quota wrong after retry"

echo "── H8: dead primary webhook falls back ──"
echo dead404 > "$FIX/curl-mode"; echo 0 > "$FIX/curl-count"; : > "$FIX/curl-urls.log"
send_discord_webhook '{"embeds":[{"title":"Y"}]}' alerts >/dev/null 2>&1 \
  && ok "fallback webhook delivers" || bad "fallback webhook failed"
grep -q 'discord.invalid/default' "$FIX/curl-urls.log" && ok "fallback candidate tried" || bad "no fallback candidate"

echo "── H7: dead MEGA / Archive detection ──"
# shellcheck disable=SC1091
source "$ROOT/scripts/repair-mirrors.sh"
MEGA_URL="https://mega"".nz/file/abc123#key"
echo mega-dead > "$FIX/curl-mode"
_is_mega_alive "$MEGA_URL"; [[ $? -eq 1 ]] && ok "dead MEGA detected" || bad "dead MEGA not detected"
echo mega-alive > "$FIX/curl-mode"
_is_mega_alive "$MEGA_URL"; [[ $? -eq 0 ]] && ok "alive MEGA detected" || bad "alive MEGA not detected"
echo mega-unknown > "$FIX/curl-mode"
_is_mega_alive "$MEGA_URL"; [[ $? -eq 2 ]] && ok "unverifiable MEGA left alone" || bad "unverifiable MEGA misclassified"
_is_mega_alive ""; [[ $? -eq 1 ]] && ok "missing MEGA needs repair" || bad "missing MEGA skipped"
echo archive-dead > "$FIX/curl-mode"
_is_archive_alive "https://archive"".org/details/item1"; [[ $? -eq 1 ]] && ok "dead Archive detected" || bad "dead Archive not detected"
echo archive-alive > "$FIX/curl-mode"
_is_archive_alive "https://archive"".org/details/item1"; [[ $? -eq 0 ]] && ok "alive Archive detected" || bad "alive Archive not detected"
echo archive-nofile > "$FIX/curl-mode"
_is_archive_alive "https://archive"".org/details/item1"; [[ $? -eq 1 ]] && ok "Archive without video needs repair" || bad "Archive without video skipped"

echo "── H7: surviving-copy verification (size/duration) ──"
head -c 200000 /dev/zero > "$FIX/src.mp4"
echo 3600 > "$FIX/ffprobe-duration"
_verify_repair_source "$FIX/src.mp4" 3600 200000 >/dev/null 2>&1 \
  && ok "matching size/duration verifies" || bad "matching source rejected"
echo 600 > "$FIX/ffprobe-duration"
_verify_repair_source "$FIX/src.mp4" 3600 200000 >/dev/null 2>&1 \
  && bad "truncated duration accepted" || ok "truncated duration rejected"
echo 3600 > "$FIX/ffprobe-duration"
_verify_repair_source "$FIX/src.mp4" 3600 2000000 >/dev/null 2>&1 \
  && bad "undersized source accepted" || ok "undersized source rejected"

echo "── H7: source chain falls through to a surviving copy ──"
REPAIR_DIR="$FIX/repair"; mkdir -p "$REPAIR_DIR"
_download_archive_file() { return 1; }
_download_url_file() { head -c 200000 /dev/zero > "$2"; }
GOT=$(_download_surviving_source "https://archive"".org/details/dead" "" \
  "https://pixeldrain"".com/u/abc123" "" "" "Title" 3600 200000 2>/dev/null)
[[ -n "$GOT" && -s "$GOT" ]] && ok "Pixeldrain surviving copy used when Archive dead" || bad "surviving copy chain failed"

echo "── H7: mirror-health stale detection in watchdog ──"
echo '{"workflow_runs":[]}' > "$FIX/runs.json"
echo '{"updated_at":"2026-01-01T00:00:00Z"}' > "$FIX/mh.json"
OUT=$(MIRROR_HEALTH_CHECK=true MIRROR_HEALTH_JSON="$FIX/mh.json" \
      MIRROR_HEALTH_NOW_EPOCH=$(date -u -d '2026-01-03T00:00:00Z' +%s) \
      bash "$ROOT/scripts/workflow-watchdog.sh" --since 0 "$FIX/runs.json")
echo "$OUT" | grep -qi 'mirror health.*stale' && ok "stale mirror-health alerts" || bad "stale mirror-health silent"
echo '{"updated_at":"2026-01-02T23:00:00Z"}' > "$FIX/mh.json"
OUT=$(MIRROR_HEALTH_CHECK=true MIRROR_HEALTH_JSON="$FIX/mh.json" \
      MIRROR_HEALTH_NOW_EPOCH=$(date -u -d '2026-01-03T00:00:00Z' +%s) \
      bash "$ROOT/scripts/workflow-watchdog.sh" --since 0 "$FIX/runs.json")
[[ -z "$OUT" ]] && ok "fresh mirror-health silent" || bad "fresh mirror-health alerted: $OUT"

echo "── Contracts ──"
grep -q 'permanent_unmet' "$ROOT/scripts/repair-mirrors.sh" \
  && ok "permanent-unmet gate present" || bad "permanent-unmet gate missing"
grep -q 'select((.archive_link' "$ROOT/scripts/repair-mirrors.sh" \
  && bad "candidates still Archive-only" || ok "candidates not Archive-only"
grep -q 'archive,gofile,pixeldrain,mega' "$ROOT/.github/workflows/repair-mirrors.yml" \
  && ok "repair destinations include archive" || bad "archive destination missing"
grep -q 'steps.result.outputs.stale' "$ROOT/.github/workflows/mirror-health.yml" \
  && ok "mirror-health stale step present" || bad "mirror-health stale step missing"
grep -q "ok('Record stream')" "$ROOT/.github/workflows/auto-issue.yml" \
  && grep -q "ok('Upload to clouds')" "$ROOT/.github/workflows/auto-issue.yml" \
  && ok "auto-issue closes only on recorded+uploaded" || bad "auto-issue gate missing"
grep -q 'DISCORD_WEBHOOK_ALERTS:-${DISCORD_WEBHOOK_URL' "$ROOT/.github/workflows/workflow-watchdog.yml" \
  && ok "watchdog failures use alerts webhook first" || bad "watchdog still reports-first"

echo
if (( FAILURES > 0 )); then echo "RESULT: ❌ $FAILURES failure(s)"; exit 1; fi
echo "RESULT: ✅ H7/H8 checks passed"
