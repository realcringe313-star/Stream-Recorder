#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# archive-chat.sh, preserve a stream's live chat BEFORE the video goes private.
#
# Streams routinely flip to private hours after airing; once that happens the
# chat is gone forever. This is the ONE implementation of "capture a chat
# replay", used by:
#   • scripts/record-stream.sh  (--output into the recording dir, so the
#     uploader can publish it minutes after the stream ends)
#   • .github/workflows/chat-archiver.yml  (default: data/chat/<id>.json)
#
# Two independent capture paths, because each fails differently:
#   1. yt-dlp --write-subs --sub-langs live_chat   (JSON Lines)
#   2. chat-downloader --output <file>             (JSON array)
# Both feed scripts/convert-chat.mjs, which normalises either dump into the
# compact replay format the dashboard serves:
#       data/chat/<video_id>.json  →  { messages: [{t,a,m,p?,k?}] }
#
# History (2026-10-30): yt-dlp's raw dump was handed straight to the dashboard,
# convert-chat could not read chat-downloader's array at all, and a non-empty
# file counted as "archived" — so a bare `[]` blocked every retry while the
# Discord card said "Live Chat: ❌ Not archived". Only real messages count now.
#
# Usage:
#   archive-chat.sh <video_url_or_id> [--output FILE] [--wait SECS] [--force]
#                   [--expected-duration SECS] [--expected-count N]
#     --output FILE   write the replay here instead of data/chat/<id>.json
#     --wait SECS     keep retrying for a replay up to SECS (post-stream lag)
#     --force         re-capture even if a complete replay already exists
#     --expected-*    completeness expectation (H9): a partial chat holding
#                     >0 messages is NOT complete and never blocks recapture.
#                     Defaults: recordings.json duration_sec / chat_messages
#                     for this video, or CHAT_EXPECTED_DURATION/COUNT env.
# Env:   CHAT_DIR (default <repo>/data/chat) · CHAT_FORCE=1 · CHAT_REPLAY_TIMEOUT
#        CHAT_RETRY_SLEEP (default 60s between --wait retries; tests set 0)
#        CHAT_SEED_URL  existing chat_url to seed the merge from (verified
#                       200/parse/count before use, never trusted blind)
# Exit:  0 complete (or already complete) · 2 nothing available · 3 tooling
#        4 private/unavailable · 5 partial kept, still incomplete (recapture)
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHAT_DIR="${CHAT_DIR:-$REPO_DIR/data/chat}"
CONVERT="$REPO_DIR/scripts/convert-chat.mjs"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mla-chat.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

input=""
output=""
wait_budget=0
force="${CHAT_FORCE:-0}"
expected_duration="${CHAT_EXPECTED_DURATION:-0}"
expected_count="${CHAT_EXPECTED_COUNT:-0}"

while (( $# > 0 )); do
    case "$1" in
        --output|-o) output="${2:?--output needs a path}"; shift 2 ;;
        --wait)      wait_budget="${2:-0}"; shift 2 ;;
        --expected-duration) expected_duration="${2:-0}"; shift 2 ;;
        --expected-count)    expected_count="${2:-0}"; shift 2 ;;
        --force)     force=1; shift ;;
        -h|--help)   sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)           input="$1"; shift ;;
    esac
done

[[ -z "$input" ]] && { echo "usage: archive-chat.sh <video_url_or_id> [--output FILE] [--wait SECS] [--force]"; exit 2; }

video_id="$(echo "$input" | grep -oE '[A-Za-z0-9_-]{11}' | tail -1 || true)"
[[ -z "$video_id" ]] && { echo "cannot parse video id from: $input"; exit 2; }

url="https://www.youtube.com/watch?v=$video_id"
if [[ -n "$output" ]]; then
    out="$output"
    mkdir -p "$(dirname "$out")"
else
    out="$CHAT_DIR/$video_id.json"
    mkdir -p "$CHAT_DIR"
fi

tool_timeout="${CHAT_REPLAY_TIMEOUT:-180}"
QUALITY="$REPO_DIR/scripts/chat/chat_quality.py"

# Expected span/count from the index when the caller did not pass them:
# duration_sec is the stream length the chat span must cover, chat_messages
# (written by publish-catbox.py) is the fullest count seen so far.
if [[ "$expected_duration" == "0" || "$expected_count" == "0" ]] \
   && [[ -f "$REPO_DIR/data/recordings.json" ]] && command -v jq >/dev/null 2>&1; then
    read -r idx_dur idx_count < <(jq -r --arg id "$video_id" \
        'first(.[] | select(.video_id == $id)) | "\(.duration_sec // 0) \(.chat_messages // 0)"' \
        "$REPO_DIR/data/recordings.json" 2>/dev/null || echo "0 0")
    [[ "$expected_duration" == "0" && "${idx_dur:-0}" =~ ^[0-9]+$ ]] && expected_duration="$idx_dur"
    [[ "$expected_count" == "0" && "${idx_count:-0}" =~ ^[0-9]+$ ]] && expected_count="$idx_count"
fi
[[ "$expected_duration" =~ ^[0-9]+$ ]] || expected_duration=0
[[ "$expected_count" =~ ^[0-9]+$ ]] || expected_count=0

# Completeness verdict for a compact replay file: echoes stats JSON,
# returns 0 complete / 5 incomplete-or-unknown / 2 empty-or-unparseable.
chat_stats() {
    python3 "$QUALITY" stats "$1" \
        --expected-duration "$expected_duration" \
        --expected-count "$expected_count" 2>/dev/null
}

# A replay counts as archived only if it actually holds messages — an empty
# `[]` / `{"messages":[]}` is a failed capture, not an archive.
message_count() {
    local f="$1"
    [[ -s "$f" ]] || { echo 0; return 0; }
    # `demo: true` is the dashboard's SAMPLE replay (data/chat/eIn7iwVa8fg.json),
    # not a capture of that video — checked before conversion, which strips the
    # flag. A JSON-Lines dump is not a single JSON object, so jq just says no.
    if jq -e '.demo == true' "$f" >/dev/null 2>&1; then
        echo 0
        return 0
    fi
    node "$CONVERT" "$f" "$TMP_DIR/probe.json" >/dev/null 2>&1 || { echo 0; return 0; }
    jq -r '(.messages // []) | length' "$TMP_DIR/probe.json" 2>/dev/null || echo 0
}

existing=$(message_count "$out")
if (( existing > 0 )) && [[ "$force" != "1" ]]; then
    # H9: >0 messages is not complete. Only a chat whose span/count cover
    # the expectation blocks recapture; a partial falls through, is merged
    # with whatever recapture finds, and can never shrink.
    if chat_stats "$out" >/dev/null; then
        echo "chat already archived complete: $video_id ($existing messages)"
        exit 0
    fi
    echo "existing chat for $video_id is partial ($existing messages) — recapturing to merge"
fi

if ! command -v node >/dev/null 2>&1; then
    echo "node is required to convert chat dumps (data/chat/*.json)"
    exit 3
fi

_chat_cookie_args() {
    [[ "${PUBLIC_STREAM_ONLY:-false}" != "true" ]] || return 0
    [[ "${COOKIE_STATUS:-}" == "valid" || "${COOKIE_STATUS:-}" == "valid_unverified" ]] || return 0
    local cfile="${COOKIES_FILE:-cookies.txt}"
    [[ -f "$cfile" && -s "$cfile" ]] || return 0
    printf '%s\n' "--cookies" "$cfile"
}

is_permanently_unavailable() {
    grep -qiE 'Private video|Video unavailable|This video (has been removed|is unavailable|is private)|members-only' \
        "$TMP_DIR/ytdlp.log" "$TMP_DIR/cdl.log" 2>/dev/null
}

# Converted candidates accumulate here across tools AND --wait attempts;
# the final write merges all of them with the existing replay, so no
# capture can overwrite a fuller one (H9).
# capture_once runs in a command-substitution subshell, so the candidate
# registry lives in a file under TMP_DIR, not a shell array.
: > "$TMP_DIR/candidates.txt"
add_candidate() {  # $1 = raw dump in any tool format
    local n conv
    conv="$TMP_DIR/cand.$(wc -l < "$TMP_DIR/candidates.txt" | tr -d ' ').json"
    n=$(message_count "$1")
    (( n > 0 )) || return 0
    node "$CONVERT" "$1" "$conv" >/dev/null 2>&1 || return 0
    echo "$conv" >> "$TMP_DIR/candidates.txt"
}
candidate_count() { wc -l < "$TMP_DIR/candidates.txt" | tr -d ' '; }
# Merged-so-far count (candidates + existing replay).
merged_count() {
    local files=() f
    (( existing > 0 )) && files+=("$out")
    while read -r f; do [[ -n "$f" ]] && files+=("$f"); done < "$TMP_DIR/candidates.txt"
    (( ${#files[@]} > 0 )) || { echo 0; return 0; }
    python3 "$QUALITY" merge "$TMP_DIR/merged.json" "${files[@]}" 2>/dev/null \
        | jq -r '.count // 0' 2>/dev/null || echo 0
}
# Is the merged-so-far chat proven complete? Unknown expectation = not
# proven, but with nothing to measure against, one good tool pass is
# accepted rather than burning every tool's timeout (callers that matter
# — workflow scan, recorder — always pass an expectation).
merged_complete() {
    (( $(candidate_count) > 0 )) || return 1
    merged_count >/dev/null
    if (( expected_duration == 0 && expected_count == 0 )); then
        return 0
    fi
    chat_stats "$TMP_DIR/merged.json" >/dev/null
}

# One pass over capture tools. Echoes the merged message count found.
capture_once() {
    local best=0
    local -a cookie_args=()
    mapfile -t cookie_args < <(_chat_cookie_args)

    if command -v yt-dlp >/dev/null 2>&1; then
        mkdir -p "$TMP_DIR/ytdlp"
        timeout "$tool_timeout" yt-dlp --skip-download --write-subs --sub-langs live_chat \
            --no-warnings --no-progress \
            ${cookie_args[@]+"${cookie_args[@]}"} \
            -o "$TMP_DIR/ytdlp/%(id)s" \
            "$url" >"$TMP_DIR/ytdlp.log" 2>&1 || true

        local cand
        cand=$(ls "$TMP_DIR/ytdlp/$video_id"*.json 2>/dev/null | head -1 || true)
        [[ -n "$cand" ]] && add_candidate "$cand"
        best=$(merged_count)
        echo "  yt-dlp: ${best} messages merged ($(tail -1 "$TMP_DIR/ytdlp.log" 2>/dev/null | cut -c1-90))" >&2
    fi

    # A partial from one tool no longer blocks the others (H9), but a
    # private video will fail everywhere — do not burn their timeouts.
    if ! merged_complete && ! is_permanently_unavailable; then
        local chat_bin=""
        if command -v chat_downloader  >/dev/null 2>&1; then chat_bin="chat_downloader"
        elif command -v chat-downloader >/dev/null 2>&1; then chat_bin="chat-downloader"
        elif python3 -c "import chat_downloader" >/dev/null 2>&1; then chat_bin="__module__"; fi

        if [[ -n "$chat_bin" ]]; then
            local cdl="$TMP_DIR/cdl.json"
            if [[ "$chat_bin" == "__module__" ]]; then
                timeout "$tool_timeout" python3 -m chat_downloader "$url" \
                    ${cookie_args[@]+"${cookie_args[@]}"} --output "$cdl" --message_groups all >"$TMP_DIR/cdl.log" 2>&1 || true
            else
                timeout "$tool_timeout" "$chat_bin" "$url" \
                    ${cookie_args[@]+"${cookie_args[@]}"} --output "$cdl" --message_groups all >"$TMP_DIR/cdl.log" 2>&1 || true
            fi
            [[ -s "$cdl" ]] && add_candidate "$cdl"
            best=$(merged_count)
            echo "  chat-downloader: ${best} messages merged ($(tail -1 "$TMP_DIR/cdl.log" 2>/dev/null | cut -c1-90))" >&2
        fi
    fi

    if ! merged_complete && ! is_permanently_unavailable && [[ -f "$REPO_DIR/scripts/live_chat_recorder.py" ]] && command -v python3 >/dev/null 2>&1; then
        local lc="$TMP_DIR/lc.jsonl"
        timeout 25 python3 "$REPO_DIR/scripts/live_chat_recorder.py" "$url" \
            --once ${cookie_args[@]+"${cookie_args[@]}"} --output "$lc" >"$TMP_DIR/lc.log" 2>&1 || true
        [[ -s "$lc" ]] && add_candidate "$lc"
        best=$(merged_count)
        echo "  live_chat_recorder: ${best} messages merged ($(tail -1 "$TMP_DIR/lc.log" 2>/dev/null | cut -c1-90))" >&2
    fi

    echo "$(merged_count)"
}

# Seed the merge from an existing chat_url only after verifying it
# (200 + parse + count); a dead or smaller link never replaces local data.
if [[ -n "${CHAT_SEED_URL:-}" ]] && command -v curl >/dev/null 2>&1; then
    if python3 "$QUALITY" verify-url "$CHAT_SEED_URL" >/dev/null 2>&1 \
       && curl -fsSL --max-time 60 "$CHAT_SEED_URL" -o "$TMP_DIR/seed.json" 2>/dev/null; then
        add_candidate "$TMP_DIR/seed.json"
        echo "  seeded merge from verified chat_url ($(merged_count) messages)"
    else
        echo "  chat_url seed unverified, ignoring: $CHAT_SEED_URL"
    fi
fi

echo " capturing live chat for $video_id (while still public)…"
best=$(capture_once)
if (( best == 0 )) && is_permanently_unavailable; then
    echo "⚠  video $video_id is private or unavailable on YouTube — skipping retries"
    exit 4
fi
retry_sleep="${CHAT_RETRY_SLEEP:-60}"
(( retry_sleep < 0 )) && retry_sleep=0
# Progress must be guaranteed: a 0s sleep (tests) would otherwise loop forever
# on the same `waited` value, so attempts are capped as well as time-boxed.
step=$(( retry_sleep > 0 ? retry_sleep : 60 ))
# --wait 0 (the default) means "one pass, no retries" — not one extra sleep.
max_attempts=$(( wait_budget > 0 ? wait_budget / step + 1 : 0 ))
waited=0
attempts=0
# Retry while nothing captured OR the merged chat is still incomplete
# (replay may still be building); each attempt merges, never replaces.
while (( attempts < max_attempts )) && ! merged_complete; do
    (( ++attempts ))
    echo "  replay not built yet, retrying (attempt ${attempts}/${max_attempts}, ${waited}/${wait_budget}s)…"
    [[ "$retry_sleep" -gt 0 ]] && sleep "$retry_sleep"
    (( waited += step ))
    best=$(capture_once)
    if is_permanently_unavailable; then
        echo "⚠  video $video_id turned private/unavailable — stopping retries"
        (( best == 0 && existing == 0 )) && exit 4
        break
    fi
done

if (( best == 0 )); then
    if (( existing > 0 )); then
        # Recapture found nothing; the partial on disk stays untouched.
        echo "⚠  recapture found nothing for $video_id — keeping existing partial ($existing messages)"
        is_permanently_unavailable && exit 4
        exit 5
    fi
    echo "⚠  no live-chat replay available for $video_id (private, none, or not processed yet)"
    exit 2
fi

# ── Read-merge-write atomically: union of existing + every candidate, so
# the result can never be smaller than what was already archived (H9). ───
merged_count >/dev/null
final_count=$(jq -r '.messages | length' "$TMP_DIR/merged.json" 2>/dev/null || echo 0)
if (( final_count < existing )); then
    echo "⚠  merged chat ($final_count) smaller than existing ($existing) — refusing to overwrite"
    exit 3
fi
tmp_out="$TMP_DIR/final.json"
cp -f "$TMP_DIR/merged.json" "$tmp_out" || { echo "⚠  chat merge failed"; exit 3; }
mv -f "$tmp_out" "$out" || { echo "⚠  could not write $out"; exit 3; }
if chat_stats "$out" >/dev/null; then
    echo "chat preserved complete → ${out} ($final_count messages)"
    exit 0
fi
if (( expected_duration == 0 && expected_count == 0 )); then
    echo "chat preserved → ${out} ($final_count messages, no expectation to verify against)"
    exit 0
fi
echo "⚠  chat preserved PARTIAL → ${out} ($final_count messages, $(chat_stats "$out" | jq -rc '.reasons // []')) — will recapture"
exit 5
