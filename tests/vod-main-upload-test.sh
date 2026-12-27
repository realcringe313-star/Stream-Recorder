#!/usr/bin/env bash
# VOD-as-main upload priority (2026-12-27): complete real VOD is MAIN on all
# services, recording backup MEGA-only (fallback to other services if MEGA
# fails); incomplete/missing VOD -> recording stays MAIN. Strict gate.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$HERE"
FAILURES=0
ok()  { echo "  ✅ $1"; }
bad() { echo "  ❌ $1"; FAILURES=$((FAILURES + 1)); }

FIX="$(mktemp -d)"
trap 'rm -rf "$FIX"' EXIT
mkdir -p "$FIX/bin"
export PATH="$FIX/bin:$PATH"
export VOD_MIN_BYTES=100
cat > "$FIX/bin/ffprobe" <<'EOF'
#!/usr/bin/env bash
args="$*"
if [[ "$args" == *"format=duration"* ]]; then
  echo "${MOCK_DUR:-3600}.0"
elif [[ "$args" == *"noaudio"* ]]; then
  echo "video"
elif [[ "$args" == *"codec_type"* ]]; then
  printf 'video\naudio\n'
fi
exit 0
EOF
chmod +x "$FIX/bin/ffprobe"
head -c 2000 /dev/zero > "$FIX/vod_complete.mp4"
head -c 2000 /dev/zero > "$FIX/vod_noaudio.mp4"
head -c 2000 /dev/zero > "$FIX/recording_backup.mp4"

# shellcheck disable=SC1091
source "$ROOT/scripts/vod-mega-backup.sh" >/dev/null 2>&1

echo "── 1: strict completeness gate ──"
[[ "$(MOCK_DUR=3600 vod_completeness "$FIX/vod_complete.mp4" 3550)" == "ok" ]] \
  && ok "complete VOD (audio+video, duration within tolerance) = ok, promotes to main" \
  || bad "complete VOD not ok"
[[ "$(MOCK_DUR=1800 vod_completeness "$FIX/vod_complete.mp4" 3550)" == "partial" ]] \
  && ok "short/partial VOD = partial, never promotes" || bad "short VOD not partial"
[[ "$(MOCK_DUR=3600 vod_completeness "$FIX/vod_noaudio.mp4" 3550)" == "partial" ]] \
  && ok "missing-audio VOD = partial, never promotes" || bad "missing-audio VOD not partial"
[[ "$(vod_completeness "$FIX/missing.mp4" 3550)" == "invalid" ]] \
  && ok "missing VOD = invalid, recording stays main" || bad "missing VOD not invalid"

echo "── 2: promotion contract in record-stream.sh ──"
grep -q 'MAIN_SOURCE="vod"' "$ROOT/scripts/record-stream.sh" \
  && ok "complete VOD sets MAIN_SOURCE=vod (all service/Discord/index links = VOD)" \
  || bad "MAIN_SOURCE=vod missing"
grep -q 'VOD_COMPLETENESS" == "ok"' "$ROOT/scripts/record-stream.sh" \
  && ok "promotion requires completeness ok (strict, no exceptions)" \
  || bad "strict completeness gate missing"
grep -q "_recording_backup.mp4" "$ROOT/scripts/record-stream.sh" \
  && ok "recording preserved separately before main swap" \
  || bad "recording preservation missing"
grep -q "RECORDING_BACKUP_IDENTICAL" "$ROOT/scripts/record-stream.sh" \
  && ok "identical-hash dedupe present" || bad "identical-hash dedupe missing"
grep -q "upload-clouds.sh recording-backup" "$ROOT/.github/workflows/stream-recorder.yml" \
  && ok "workflow uploads recording backup after main + VOD MEGA steps" \
  || bad "recording-backup workflow step missing"
grep -q "main_source" "$ROOT/scripts/update-links.sh" \
  && ok "index records main_source" || bad "index main_source missing"
grep -q "Recording Backup (MEGA only)" "$ROOT/scripts/discord-notify.sh" \
  && ok "Discord shows recording MEGA backup as secondary link" \
  || bad "Discord secondary backup link missing"

echo "── 3: recording backup upload routing ──"
# shellcheck disable=SC1091
source "$ROOT/scripts/upload-clouds.sh" >/dev/null 2>&1
CALLS="$FIX/calls.log"; : > "$CALLS"
MOCK_MEGA_OK=1
upload_to_mega_with_failover() {
  echo "mega" >> "$CALLS"
  if [[ "$MOCK_MEGA_OK" == "1" ]]; then
    MEGA_LINKS=("RecordingBackup|https://mega.nz/file/BACKUP#key"); return 0
  fi
  return 1
}
upload_to_gofile()     { echo "gofile" >> "$CALLS"; GOFILE_LINKS=("RecordingBackup|https://gofile.io/d/BK"); return 0; }
upload_to_pixeldrain() { echo "pixeldrain" >> "$CALLS"; PIXELDRAIN_LINKS=("RecordingBackup|https://pixeldrain.com/u/BK"); return 0; }
upload_to_archive()    { echo "archive chat_skip=${ARCHIVE_SKIP_CHAT:-false}" >> "$CALLS"; ARCHIVE_LINKS=("RecordingBackup|https://archive.org/details/bk|bk"); return 0; }
upload_to_dropdrive()  { echo "dropdrive" >> "$CALLS"; ST0807_LINKS=("RecordingBackup|https://dropdrive.rip/d/BK"); return 0; }
upload_to_vikingfile() { echo "vikingfile" >> "$CALLS"; VIKINGFILE_LINKS=("RecordingBackup|https://vikingfile.com/f/BK"); return 0; }
export MEGA_SKIP=false GOFILE_SKIP=false PIXELDRAIN_SKIP=false ARCHIVE_SKIP=false
export DROPDRIVE_SKIP=false ST0807_SKIP=false VIKINGFILE_SKIP=false
export RECORDING_BACKUP_FILE="$FIX/recording_backup.mp4"

# 3a VOD main + MEGA ok -> MEGA only, verified link
: > "$CALLS"; MOCK_MEGA_OK=1
VOD_IS_MAIN=true RECORDING_BACKUP_IDENTICAL=false upload_recording_backup >/dev/null 2>&1
[[ "$(cat "$CALLS")" == "mega" ]] && ok "VOD-main: recording uploaded ONLY to MEGA" \
  || bad "VOD-main calls: $(tr '\n' ',' < "$CALLS")"
[[ "${RECORDING_BACKUP_MEGA_LINK:-}" == "https://mega.nz/file/BACKUP#key" \
   && "${RECORDING_BACKUP_UPLOAD:-}" == "mega_only" ]] \
  && ok "recording backup MEGA link verified + recorded" || bad "backup MEGA link not recorded"

# 3b VOD main + MEGA fails -> fallback other services, chat stays on main
: > "$CALLS"; MOCK_MEGA_OK=0
VOD_IS_MAIN=true RECORDING_BACKUP_IDENTICAL=false upload_recording_backup >/dev/null 2>&1
grep -q "^gofile$" "$CALLS" && grep -q "^archive chat_skip=true$" "$CALLS" \
  && ok "MEGA failure falls back to other services, chat not re-attached" \
  || bad "fallback calls: $(tr '\n' ',' < "$CALLS")"
[[ "${RECORDING_BACKUP_UPLOAD:-}" == "fallback_other_services" \
   && "${RECORDING_BACKUP_FALLBACK_LINKS:-}" == *"gofile|https://gofile.io/d/BK"* ]] \
  && ok "fallback links recorded" || bad "fallback links not recorded"

# 3c identical hash -> no second upload, reuse main MEGA link
: > "$CALLS"; MOCK_MEGA_OK=1
export MEGA_LINKS="HD|https://mega.nz/file/MAIN#key"
VOD_IS_MAIN=true RECORDING_BACKUP_IDENTICAL=true upload_recording_backup >/dev/null 2>&1
[[ ! -s "$CALLS" && "${RECORDING_BACKUP_MEGA_LINK:-}" == "https://mega.nz/file/MAIN#key" ]] \
  && ok "identical hash: deduped, main MEGA link reused" || bad "identical hash not deduped"

# 3d recording main (VOD failed/incomplete) -> no backup upload at all
: > "$CALLS"
VOD_IS_MAIN=false RECORDING_BACKUP_IDENTICAL=false upload_recording_backup >/dev/null 2>&1
[[ ! -s "$CALLS" && "${RECORDING_BACKUP_UPLOAD:-}" == "not_needed" ]] \
  && ok "recording-main: recording goes to all services as main, no backup step" \
  || bad "recording-main backup step not a no-op"

echo ""
if (( FAILURES == 0 )); then echo "✅ vod-main-upload: all checks passed"; exit 0; fi
echo "❌ vod-main-upload: $FAILURES failure(s)"; exit 1
