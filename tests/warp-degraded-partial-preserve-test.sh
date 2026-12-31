#!/usr/bin/env bash
# H3/H4 regression:
#  H3 WARP failure must not hard-abort before detection: best-effort +
#     one retry + degraded proceed, github.token fallback for GH_PAT.
#  H4 partials never overwritten/deleted: per-method filenames, validator
#     keeps too-small/invalid files, segments/raw deleted only after a
#     duration-cover check.
set -uo pipefail
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$TEST_DIR/.." && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
ok(){ echo "  PASS: $1"; PASS=$((PASS+1)); }
bad(){ echo "  FAIL: $1"; FAIL=$((FAIL+1)); }

# ── H3 contract (YAML) ────────────────────────────────────────────────────
python3 - "$REPO" <<'PY' && ok "H3 workflow contract" || bad "H3 workflow contract"
import sys, yaml
repo = sys.argv[1]
for wf in ("stream-recorder.yml", "stream-sniper.yml"):
    doc = yaml.safe_load(open(f"{repo}/.github/workflows/{wf}"))
    steps = [s for j in doc["jobs"].values() for s in j.get("steps", [])]
    names = [s.get("name", "") for s in steps]
    assert not any("Abort, WARP" in n for n in names), f"{wf}: abort step remains"
    warp = next(s for s in steps if s.get("id") == "warp")
    assert warp.get("continue-on-error") is True, f"{wf}: warp not best-effort"
    retry = next(s for s in steps if s.get("id") == "warp_retry")
    assert retry.get("continue-on-error") is True
    assert "steps.warp.outcome == 'failure'" in str(retry.get("if", ""))
    degraded = next(s for s in steps if "degraded" in s.get("name", ""))
    assert "warp_retry.outcome == 'failure'" in str(degraded.get("if", ""))
    assert "exit 1" not in str(degraded.get("run", ""))
    # detection still present after warp steps
    assert any("etect" in n for n in names), f"{wf}: no detection step"
main = open(f"{repo}/.github/workflows/stream-recorder.yml").read()
assert "secrets.GH_PAT || github.token" in main, "github.token fallback missing"
PY

# ── H4 contract ───────────────────────────────────────────────────────────
grep -q 'method_output="${output_base%.mp4}_${fn#record_method_}.mp4"' "$REPO/scripts/record-stream.sh" \
  && ok "per-method output filename" || bad "per-method filename missing"
grep -q 'vod_output="${vod_output_base}_${client}.mp4"' "$REPO/scripts/record-stream.sh" \
  && ok "per-client VOD rescue filename" || bad "VOD rescue filename shared"
if grep -A2 'File too small' "$REPO/scripts/record-stream.sh" | grep -q 'rm -f'; then
  bad "validator still deletes too-small partial"
else ok "validator preserves too-small partial"; fi
grep -q '_merge_covers_segments' "$REPO/scripts/record-stream.sh" \
  && ok "merge duration-cover gate present" || bad "merge gate missing"
grep -q 'Raw removed after duration verify' "$REPO/scripts/post-process.sh" \
  && ok "raw delete gated on duration compare" || bad "raw delete ungated"
grep -q 'Split into ${part_count} parts, duration verified' "$REPO/scripts/post-process.sh" \
  && ok "split delete gated on duration compare" || bad "split delete ungated"

# ── H4 behaviour ──────────────────────────────────────────────────────────
export RECORD_DIR="$WORK/record" SEGMENTS_DIR="$WORK/record/segments"
export MIN_FILE_SIZE_KB=100
mkdir -p "$SEGMENTS_DIR" "$RECORD_DIR/method_logs"
# shellcheck disable=SC1091
source "$REPO/scripts/record-stream.sh" >/dev/null 2>&1
export MIN_FILE_SIZE_KB=100

printf 'tiny-partial' > "$SEGMENTS_DIR/segment_001_d.mp4"
validate_recorded_file "$SEGMENTS_DIR/segment_001_d.mp4" >/dev/null 2>&1
[[ -f "$SEGMENTS_DIR/segment_001_d.mp4" ]] \
  && ok "too-small partial kept on disk" || bad "too-small partial deleted"

if command -v ffmpeg >/dev/null 2>&1 && command -v ffprobe >/dev/null 2>&1; then
  for n in 1 2; do
    ffmpeg -y -v error -f lavfi -i testsrc=duration=6:size=320x240:rate=10 \
      -f lavfi -i sine=frequency=440:duration=6 -shortest \
      -c:v libx264 -preset ultrafast -c:a aac "$SEGMENTS_DIR/seg$n.mp4"
  done
  RECORDED_FILES=("$SEGMENTS_DIR/seg1.mp4" "$SEGMENTS_DIR/seg2.mp4")
  # short output (6s) must NOT cover 12s of segments
  _merge_covers_segments "$SEGMENTS_DIR/seg1.mp4" >/dev/null 2>&1 \
    && bad "short merge wrongly covers segments" || ok "short merge rejected by duration gate"
  # real merge covers and only then segments are removed
  if merge_segments "$WORK/merged.mp4" >/dev/null 2>&1 && [[ -s "$WORK/merged.mp4" ]]; then
    ok "merge produced output"
    dur=$(get_video_duration "$WORK/merged.mp4")
    (( dur >= 10 )) && ok "merged duration ${dur}s covers segments" || bad "merged duration ${dur}s short"
    [[ ! -f "$SEGMENTS_DIR/seg1.mp4" && ! -f "$SEGMENTS_DIR/seg2.mp4" ]] \
      && ok "segments removed only after verified merge" || bad "segments kept after verified merge"
  else
    bad "merge_segments failed"
  fi
else
  echo "  SKIP: ffmpeg/ffprobe unavailable for merge behaviour"
fi

echo "warp-degraded-partial-preserve: $PASS passed, $FAIL failed"
(( FAIL == 0 ))
