#!/usr/bin/env bash
# H5/H6 regression: new-ID restart visibility + disk safety.
#  H5: re-detection BEFORE post-process, isolated env/output, dispatch
#      continuation on a different live ID; C1 step skips if dispatched.
#  H6: format capped at 1080p with /best fallback, budget disk gate,
#      supervisor disk monitor stops gracefully preserving the partial
#      and halting cascade/loop, transcode timeout + skip conditions.
set -uo pipefail
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$TEST_DIR/.." && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
ok(){ echo "  PASS: $1"; PASS=$((PASS+1)); }
bad(){ echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
WF="$REPO/.github/workflows/stream-recorder.yml"
RS="$REPO/scripts/record-stream.sh"
PP="$REPO/scripts/post-process.sh"
CFG="$REPO/scripts/config.env"

# ── H5 contracts ──────────────────────────────────────────────────────────
redetect_line=$(grep -n 'Re-detect live before post-process' "$WF" | head -1 | cut -d: -f1)
post_line=$(grep -n 'name: "Post-process"' "$WF" | head -1 | cut -d: -f1)
record_line=$(grep -n 'name: "Record stream"' "$WF" | head -1 | cut -d: -f1)
if [[ "$record_line" =~ ^[0-9]+$ && "$redetect_line" =~ ^[0-9]+$ && "$post_line" =~ ^[0-9]+$ ]] \
   && (( record_line < redetect_line && redetect_line < post_line )); then
  ok "H5 re-detection runs after record, before post-process"
else
  bad "H5 step ordering record=$record_line redetect=$redetect_line post=$post_line"
fi
grep -q 'export GITHUB_ENV="$redetect_dir/env"' "$WF" \
  && grep -q 'export GITHUB_OUTPUT="$redetect_dir/output"' "$WF" \
  && grep -q 'export RECORD_DIR="$redetect_dir"' "$WF" \
  && ok "H5 detection isolated: cannot clobber segment STREAM_* env/output/thumbnail" \
  || bad "H5 isolation missing"
grep -q 'timeout 180 bash scripts/detect-stream.sh' "$WF" \
  && grep -q 'Stream RESTARTED with new ID' "$WF" \
  && grep -q 'CONTINUATION_DISPATCHED=true' "$WF" \
  && grep -q 'Continuation already dispatched before post-process (H5)' "$WF" \
  && ok "H5 bounded detect, new-ID dispatch, C1 dedupe" \
  || bad "H5 dispatch contract missing"

# ── H6 format cap ─────────────────────────────────────────────────────────
if grep -q 'bestvideo\[ext=mp4\]' "$RS" || grep -q '"bestvideo+bestaudio/best"' "$RS"; then
  bad "unbounded yt-dlp format still present"
else
  ok "no unbounded yt-dlp format"
fi
n=$(grep -c 'height<=1080' "$RS")
(( n >= 12 )) && ok "1080p cap on $n format selections" || bad "only $n capped formats"
grep -q 'best\[height<=1080\]/best' "$RS" \
  && ok "format fallback /best preserved (never no-format)" \
  || bad "format fallback missing"
n=$(grep -c '1080p60,1080p,best' "$RS")
(( n >= 2 )) && ok "streamlink quality capped with best fallback ($n calls)" \
  || bad "streamlink cap missing ($n)"

# ── H6 gate + transcode contracts ─────────────────────────────────────────
grep -q 'MIN_DISK_SPACE_GB="${MIN_DISK_SPACE_GB:-12}"' "$CFG" \
  && grep -q 'check_disk_space "${MIN_DISK_SPACE_GB:-12}"' "$WF" \
  && ! grep -q 'check_disk_space 3' "$WF" \
  && ok "budget disk gate 12 GB wired from config (not hardcoded 3)" \
  || bad "disk gate contract missing"
grep -q 'timeout "${TRANSCODE_TIMEOUT_SEC:-1200}" ffmpeg' "$PP" \
  && grep -q 'preset veryfast' "$PP" \
  && grep -q 'Skipping H.264 transcode' "$PP" \
  && ok "transcode timeout + veryfast + skip on low time/disk" \
  || bad "transcode contract missing"
grep -q 'timeout "${MERGE_TIMEOUT_SEC:-1800}" ffmpeg' "$RS" \
  && ok "merge re-encode timeout" || bad "merge timeout missing"

# ── H6 functional: disk-low stop preserves partial + marker ───────────────
export RECORD_DIR="$WORK/record" SEGMENTS_DIR="$WORK/record/segments"
export MAX_RECORD_DURATION=60 MIN_FILE_SIZE_KB=1 METHOD_RETRY_DELAY=0
mkdir -p "$SEGMENTS_DIR" "$RECORD_DIR/method_logs"
# shellcheck disable=SC1091
source "$RS" >/dev/null 2>&1
export RECORD_STALL_SEC=30 RECORD_STALL_STARTUP_SEC=30 RECORD_STALL_POLL_SEC=1 RECORD_STALL_KILL_GRACE_SEC=2
export RECORD_DISK_FLOOR_GB=2
is_stream_still_live(){ return 0; }
_disk_free_gb(){ echo 1; }  # below the 2 GB floor
fake_write_hang(){ printf 'partial-bytes' > "$2"; sleep 30; }
RECORD_DEADLINE_EPOCH=$(( $(date +%s) + 60 )); export RECORD_DEADLINE_EPOCH
rm -f "$(_disk_low_marker)"
t0=$(date +%s)
_run_method_supervised fake_write_hang "T: disk" "https://youtu.be/x" \
  "$SEGMENTS_DIR/segment_001_t.mp4" "$RECORD_DIR/method_logs/t.log" >/dev/null 2>&1
rc=$?; elapsed=$(( $(date +%s) - t0 ))
[[ "$rc" == "124" ]] && ok "disk-low method stopped rc=124" || bad "rc=$rc"
(( elapsed < 15 )) && ok "disk-low stop fast (${elapsed}s, not 30s hang)" || bad "elapsed=${elapsed}s"
[[ -s "$SEGMENTS_DIR/segment_001_t.mp4" ]] && ok "partial preserved on disk-low stop" || bad "partial lost"
[[ -f "$(_disk_low_marker)" ]] && ok "disk-low marker set (cascade/loop halt)" || bad "marker missing"
grep -q 'Disk-low stop marker present; halting method cascade' "$RS" \
  && grep -q 'Disk-low stop: finalizing captured segments' "$RS" \
  && ok "cascade + segment loop halt on disk-low marker" \
  || bad "marker halt contract missing"
# healthy disk: no false stop
_disk_free_gb(){ echo 80; }
rm -f "$(_disk_low_marker)"
fake_ok(){ printf 'done' > "$2"; return 0; }
_run_method_supervised fake_ok "T: ok" "https://youtu.be/x" \
  "$SEGMENTS_DIR/segment_002_t.mp4" "$RECORD_DIR/method_logs/t2.log" >/dev/null 2>&1 \
  && ok "healthy disk: method completes normally" || bad "healthy-disk method failed"
[[ ! -f "$(_disk_low_marker)" ]] && ok "healthy disk: no marker" || bad "marker set on healthy disk"

echo "h5-h6-restart-disk: $PASS passed, $FAIL failed"
(( FAIL == 0 ))
