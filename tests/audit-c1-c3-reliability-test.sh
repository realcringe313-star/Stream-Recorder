#!/usr/bin/env bash
# Audit C1-C3 regression tests (2026-12-26 reliability audit).
# C1: same video ID + still live => record continuation; same ID + ended => skip.
#     Workflow dispatches a continuation when a segment ends still live.
# C2: rescue artifact gated on explicit step outcomes (not failure() alone),
#     30-day retention, final gate fails the job after preservation.
# C3: lock defers only for the same video; a fresh lock whose owner run is
#     completed is stolen instead of blocking the night for the 6h TTL.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

# ── C1 duplicate decision ────────────────────────────────────────────────────
# shellcheck disable=SC1091
source "$ROOT/scripts/utils.sh"
# shellcheck disable=SC1091
source "$ROOT/scripts/detect-stream.sh"

if _duplicate_should_skip "abcdefghijk" "abcdefghijk" "true"; then
    bad "C1 same ID + still live must RECORD continuation, not skip"
else
    ok "C1 same ID + still live => record continuation"
fi
if _duplicate_should_skip "abcdefghijk" "abcdefghijk" "false"; then
    ok "C1 same ID + ended => skip duplicate"
else
    bad "C1 same ID + ended must skip"
fi
if _duplicate_should_skip "abcdefghijk" "lmnopqrstuv" "false"; then
    bad "C1 different ID must never skip"
else
    ok "C1 different ID => record"
fi
if _duplicate_should_skip "" "abcdefghijk" "false"; then
    bad "C1 no last ID must never skip"
else
    ok "C1 no last ID => record"
fi

# C1 export path: a confirmed-live same-ID detection exports is_live=true.
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export GITHUB_OUTPUT="$TMP/out" GITHUB_ENV="$TMP/env" RECORD_DIR="$TMP/rec"
mkdir -p "$RECORD_DIR"; : > "$GITHUB_OUTPUT"; : > "$GITHUB_ENV"
github_api_read_content() { printf 'abcdefghijk'; }
DETECTED_VIDEO_ID="abcdefghijk" DETECTED_TITLE="Live" DETECTED_CHANNEL="Chan"
DETECTED_THUMBNAIL="" DETECTED_METHOD="Redirect Check (/live)"
DETECTED_URL="https://www.youtube.com/watch?v=abcdefghijk"
ENABLE_DUPLICATE_CHECK=true _export_detection_results >/dev/null 2>&1
if grep -q '^is_live=true$' "$GITHUB_OUTPUT" && grep -q '^duplicate_continuation=true$' "$GITHUB_OUTPUT"; then
    ok "C1 export: still-live same ID exports is_live=true continuation"
else
    bad "C1 export: still-live same ID did not export continuation: $(cat "$GITHUB_OUTPUT")"
fi

# C1 export path: force_record of an ended same-ID video skips.
: > "$GITHUB_OUTPUT"; : > "$GITHUB_ENV"
DETECTED_METHOD="force_record"
is_stream_still_live() { return 1; }
ENABLE_DUPLICATE_CHECK=true _export_detection_results >/dev/null 2>&1
if grep -q '^is_live=false$' "$GITHUB_OUTPUT"; then
    ok "C1 export: ended same ID exports is_live=false"
else
    bad "C1 export: ended same ID did not skip: $(cat "$GITHUB_OUTPUT")"
fi

# ── C1/C2 workflow contract ──────────────────────────────────────────────────
WF="$ROOT/.github/workflows/stream-recorder.yml"
grep -q 'Dispatch continuation if stream still live' "$WF" \
    && ok "C1 workflow has continuation dispatch step" \
    || bad "C1 workflow missing continuation dispatch step"
grep -q 'wait_for_live' "$WF" && grep -q 'is_stream_still_live' "$WF" \
    && ok "C1 continuation checks still-live and dispatches wait_for_live" \
    || bad "C1 continuation step incomplete"
grep -q "steps.upload.outcome == 'failure'" "$WF" \
    && grep -q "steps.emergency_upload.outcome != 'success'" "$WF" \
    && grep -q "steps.record.outputs.recording_success != 'true'" "$WF" \
    && ok "C2 artifact/final-gate use explicit step outcomes" \
    || bad "C2 explicit outcome gating missing"
grep -q 'retention-days: 30' "$WF" \
    && ok "C2 rescue artifact retention is 30 days" \
    || bad "C2 rescue artifact retention not 30 days"
if grep -qE '^[[:space:]]+if: failure\(\)$' "$WF"; then
    bad "C2 artifact still gated on failure() alone"
else
    ok "C2 artifact no longer gated on failure() alone"
fi
grep -q 'Fail job if recording or all uploads failed' "$WF" \
    && ok "C2 final gate step present" \
    || bad "C2 final gate step missing"
# Artifact must come before Cleanup, final gate before Cleanup too.
art_line=$(grep -n 'Upload partial recording on failure' "$WF" | head -1 | cut -d: -f1)
gate_line=$(grep -n 'Fail job if recording or all uploads failed' "$WF" | head -1 | cut -d: -f1)
clean_line=$(grep -n 'name: "Cleanup"' "$WF" | head -1 | cut -d: -f1)
if [[ -n "$art_line" && -n "$gate_line" && -n "$clean_line" ]] \
   && (( art_line < clean_line && gate_line < clean_line )); then
    ok "C2 artifact + final gate run before cleanup"
else
    bad "C2 ordering wrong (artifact=$art_line gate=$gate_line cleanup=$clean_line)"
fi

# ── C3 lock behaviour ────────────────────────────────────────────────────────
# Mock curl: lock read/write go through utils github_api_* (contents API);
# owner liveness hits /actions/runs/<id>. OWNER_STATUS drives the latter.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/curl" <<'SH'
#!/usr/bin/env bash
method=GET; payload=''; output=''; url=''
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
  case "${args[i]}" in
    -X) method="${args[i+1]}" ;;
    -d) payload="${args[i+1]}" ;;
    -o) output="${args[i+1]}" ;;
    http*) url="${args[i]}" ;;
  esac
done
if [[ "$url" == *"/actions/runs/"* ]]; then
  printf '{"status":"%s"}' "${OWNER_STATUS:-completed}"
  exit 0
fi
if [[ "$method" == PUT ]]; then
  jq -r '.content' < "${payload#@}" | base64 -d > "$MOCK_STATE/written"
  printf '{"commit":{"sha":"offline"}}' > "$output"
  printf '200'
else
  now=$(date +%s)
  jq -n --arg vid "$REMOTE_VIDEO" --argjson ts "$now" \
    '{sha:"1",content:({video_id:$vid,owner:"sniper",run_id:"200",started_at_epoch:$ts}|tojson|@base64)}'
fi
SH
chmod +x "$TMP/bin/curl"
export MOCK_STATE="$TMP"

run_lock() { # remote_video my_video owner_status -> rc; written lock in $TMP/written
    rm -f "$TMP/written"
    PATH="$TMP/bin:$PATH" REMOTE_VIDEO="$1" OWNER_STATUS="$3" \
    GH_PAT='test-token' GITHUB_REPOSITORY='owner/repo' GITHUB_RUN_ID=100 \
    GH_WRITE_MAX_ATTEMPTS=1 \
    bash -c '
        source "$1/scripts/utils.sh"
        source "$1/scripts/recording-lock.sh"
        lock_acquire "$2" recorder
    ' _ "$ROOT" "$2" >/dev/null 2>&1
}

run_lock abcdefghijk abcdefghijk completed; rc=$?
if [[ $rc -eq 0 ]] && grep -q '"run_id": *"100"\|"run_id":"100"' "$TMP/written" 2>/dev/null; then
    ok "C3 fresh lock with completed owner run is stolen"
else
    bad "C3 dead-owner lock not stolen (rc=$rc)"
fi

run_lock abcdefghijk abcdefghijk in_progress; rc=$?
if [[ $rc -eq 1 ]]; then
    ok "C3 fresh lock with live owner run still defers same video"
else
    bad "C3 live-owner lock must defer (rc=$rc)"
fi

run_lock abcdefghijk lmnopqrstuv in_progress; rc=$?
if [[ $rc -eq 0 && ! -f "$TMP/written" ]]; then
    ok "C3 different video records without overwriting other lock"
else
    bad "C3 different video blocked or overwrote lock (rc=$rc)"
fi

echo "audit C1-C3: $PASS passed, $FAIL failed"
(( FAIL == 0 )) || exit 1
echo "GREEN: audit C1-C3 reliability controls passed"
