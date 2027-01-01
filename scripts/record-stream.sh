#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  STREAM RECORDER, BULLETPROOF RECORDING ENGINE                               ║
# ║  6-method, 3-attempt approach to guarantee successful recording.             ║
# ║  Methods: web → tv → ios → android_vr → mweb → streamlink                    ║
# ║  Each attempt checks if stream is still live before retrying.                ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/utils.sh"
source "$SCRIPT_DIR/detect-stream.sh"
# Real-browser session helper (SeleniumBase CDP default). Defines browser_mint_session,
# browser_session_jq, browser_assist_mode. Sourcing is side-effect free: the
# browser only launches when a method actually asks for a session.
source "$SCRIPT_DIR/browser-session.sh"

# ═══════════════════════════════════════════════════════════════════════════════
#  CONFIGURATION
# ═══════════════════════════════════════════════════════════════════════════════

RECORD_DIR="${RECORD_DIR:-/tmp/stream-recorder}"
SEGMENTS_DIR="${RECORD_DIR}/segments"
COOKIES_FILE="${COOKIES_FILE:-cookies.txt}"
RECORDED_FILES=()
RECORDING_SUCCESS=false

# v4: per-method failure log so Discord notification can tell us WHY each method failed
mkdir -p "${RECORD_DIR}/method_logs"
METHOD_FAILURE_LOG="${RECORD_DIR}/method_logs/failures.log"
: > "$METHOD_FAILURE_LOG"
_log_method_failure() {
  local method_name="$1"
  local status="$2"
  local video_url="$3"
  local output_file="$4"
  local last_err="${5:-}"
  {
    echo "==== ${method_name} FAILED at $(now_pkt) ===="
    echo "Status: ${status}"
    echo "URL: ${video_url}"
    echo "Output: ${output_file}"
    echo "--- last stderr ---"
    echo "${last_err}"
    echo ""
  } >> "$METHOD_FAILURE_LOG" 2>/dev/null || true
}
export -f _log_method_failure

# Custom duration mode: when set, we record from "now" (no --live-from-start)
# so the timeout produces a file of approximately the requested length.
CUSTOM_DURATION_MODE="${CUSTOM_DURATION_MODE:-false}"

# ─────────────────────────────────────────────────────────────────────────────
# PUBLIC_STREAM_ONLY (default: false, HYBRID mode)
#   Set to "true" only if you NEVER want cookie-based methods to run.
#
#   HYBRID MODE (the default):
#     • Cookieless methods (H ytarchive, I streamlink, D androidvr, L
#       tv_samsung, M visionos, C mediaconnect, G/E/F) run FIRST, fastest
#       path, no cookie risk.
#     • Cookie-based methods (A web_creator, B tv_embedded, N
#       tv_downgraded/web) run as a
#       fallback if the cookieless methods all bail. This is what catches
#       sign-in-required / age-restricted / membership streams.
#     • Stale cookies can't break a public-stream recording (cookieless
#       runs first), but valid cookies rescue a LOGIN_REQUIRED stream
#       that would otherwise be missed (real failure on 2026-06-27 with
#       stream WOqZf9Myz_c).
#
#   PURE COOKIELESS (PUBLIC_STREAM_ONLY=true):
#     • Methods A/B/N + VOD-rescue cookie fallback all skipped
#     • Recommended only if you're certain ALL streams will be fully public
# ─────────────────────────────────────────────────────────────────────────────
PUBLIC_STREAM_ONLY="${PUBLIC_STREAM_ONLY:-false}"

# True only for an explicitly enabled, verified operator-cookie fallback.
# PUBLIC_STREAM_ONLY=true is a hard no-cookie contract for every HTTP adapter.
recording_cookies_allowed() {
    [[ "${PUBLIC_STREAM_ONLY:-false}" != "true" ]] || return 1
    [[ "${COOKIE_STATUS:-}" == "valid" || "${COOKIE_STATUS:-}" == "valid_unverified" ]] || return 1
    [[ -f "${COOKIES_FILE:-cookies.txt}" && -s "${COOKIES_FILE:-cookies.txt}" ]]
}

# ═══════════════════════════════════════════════════════════════════════════════
#  METHOD TELEMETRY — which method actually won, and what it authenticated with
#
#  The Discord "ARCHIVED" card never said HOW the file was captured, so
#  "did it use the CDP browser or cookies?" was unanswerable after the fact
#  (2026-10-30). The cascade now records the winning method as it returns:
#      RECORD_METHOD_DESC  "K: Real browser session (SeleniumBase cdp)"
#      RECORD_METHOD_CODE  "K"
#      RECORD_METHOD_TOOL  "SeleniumBase CDP + ffmpeg"
#      RECORD_METHOD_AUTH  "cookieless" | "cookies" | "browser jar"
#  These flow to GITHUB_ENV, so the notification step, links.txt and the run
#  summary all report the same thing.
# ═══════════════════════════════════════════════════════════════════════════════

RECORD_METHOD_DESC=""
RECORD_METHOD_CODE=""
RECORD_METHOD_TOOL=""
RECORD_METHOD_AUTH=""

# <method-function> → "tool|auth-class". Tool names live next to the scorer so
# a rename in one place cannot silently mislabel a recording.
method_meta() {
    case "$1" in
        record_method_a) echo "yt-dlp (web_creator)|cookies" ;;
        record_method_b) echo "yt-dlp (tv_embedded)|cookies" ;;
        record_method_c) echo "yt-dlp (mediaconnect)|cookieless" ;;
        record_method_d) echo "yt-dlp (android_vr)|cookieless" ;;
        record_method_e) echo "yt-dlp (mweb)|cookieless" ;;
        record_method_f) echo "streamlink (default)|cookieless" ;;
        record_method_g) echo "yt-dlp (default)|cookieless" ;;
        record_method_h) echo "ytarchive|cookieless" ;;
        record_method_i) echo "streamlink (hardened)|cookieless" ;;
        record_method_j) echo "ffmpeg (HLS manifest)|cookieless" ;;
        record_method_l) echo "yt-dlp (tv_samsung)|cookieless" ;;
        record_method_m) echo "yt-dlp (visionos)|cookieless" ;;
        record_method_n) echo "yt-dlp (tv_downgraded,web)|cookies" ;;
        record_method_k)
            if [[ "$(browser_mode 2>/dev/null || echo cdp)" == "uc" ]]; then
                echo "SeleniumBase UC + yt-dlp|browser jar"
            else
                echo "SeleniumBase CDP + ffmpeg|cookieless"
            fi ;;
        *) echo "unknown|unknown" ;;
    esac
}

# _note_recording_method <desc> <tool> <auth>
_note_recording_method() {
    RECORD_METHOD_DESC="$1"
    RECORD_METHOD_CODE="${1%%:*}"
    RECORD_METHOD_TOOL="$2"
    RECORD_METHOD_AUTH="$3"
    set_env "RECORD_METHOD_DESC" "$RECORD_METHOD_DESC"
    set_env "RECORD_METHOD_CODE" "$RECORD_METHOD_CODE"
    set_env "RECORD_METHOD_TOOL" "$RECORD_METHOD_TOOL"
    set_env "RECORD_METHOD_AUTH" "$RECORD_METHOD_AUTH"
}

# _note_recording_method_for <method-function> <label>
_note_recording_method_for() {
    local fn="$1" label="$2" meta tool auth
    meta=$(method_meta "$fn")
    tool="${meta%%|*}"
    auth="${meta#*|}"
    _note_recording_method "$label" "$tool" "$auth"
    log_info "  Method telemetry: ${label} → ${tool} (${auth})"
}

# ═══════════════════════════════════════════════════════════════════════════════
# ═══════════════════════════════════════════════════════════════════════════════
#  RECORDING METHOD A: Cookies + web_creator Player
#  web_creator bypasses the n-challenge that blocks the regular 'web' client
# ═══════════════════════════════════════════════════════════════════════════════

record_method_a() {
    local video_url="$1"
    local output_file="$2"
    local user_agent
    user_agent=$(rotate_user_agent)
    
    log_info "  Method A: Cookies + web_creator player"

    # Permanent cookieless mode for public streams
    if [[ "${PUBLIC_STREAM_ONLY:-false}" == "true" ]]; then
        log_info "  Method A: Skipped (PUBLIC_STREAM_ONLY=true, cookieless permanent mode)"
        return 1
    fi

    # Cookie methods are BONUS paths — they may only run when cookies are
    # verified usable. Stale/unverified cookies must never add failed-method
    # noise to a recording that cookieless methods should handle.
    if [[ "${COOKIE_STATUS:-}" != "valid" && "${COOKIE_STATUS:-}" != "valid_unverified" ]]; then
        log_warn "  Cookies not verified (${COOKIE_STATUS:-missing}), skipping"
        return 1
    fi
    
    local live_start_flag="--live-from-start"
    [[ "$CUSTOM_DURATION_MODE" == "true" ]] && live_start_flag=""
    
    timeout "${MAX_RECORD_DURATION:-18000}" yt-dlp \
        --socket-timeout "${YTDLP_SOCKET_TIMEOUT:-30}" --retries "${YTDLP_RETRIES:-10}" --fragment-retries "${YTDLP_FRAGMENT_RETRIES:-10}" \
        --cookies "$COOKIES_FILE" \
        --extractor-args "youtube:player_client=web_creator" \
        --user-agent "$user_agent" \
        --no-part \
        --no-continue \
        --no-check-certificates \
        $live_start_flag \
        --concurrent-fragments "${CONCURRENT_FRAGMENTS:-4}" \
        --fixup never \
        -f "bestvideo[height<=1080][ext=mp4]+bestaudio[ext=m4a]/bestvideo[height<=1080]+bestaudio/best[height<=1080]/best" \
        --merge-output-format mp4 \
        -o "$output_file" \
        "$video_url" 2>&1 | tail -5
    
    local status=${PIPESTATUS[0]}
    [[ "$status" == "124" ]] && return 0
    return "$status"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  RECORDING METHOD B: Cookies + tv_embedded Player
#  Embedded TV player, bypasses n-challenge and most bot detection
# ═══════════════════════════════════════════════════════════════════════════════

record_method_b() {
    local video_url="$1"
    local output_file="$2"
    local user_agent
    user_agent=$(rotate_user_agent)
    
    log_info "  Method B: Cookies + tv_embedded player"

    # Permanent cookieless mode for public streams
    if [[ "${PUBLIC_STREAM_ONLY:-false}" == "true" ]]; then
        log_info "  Method B: Skipped (PUBLIC_STREAM_ONLY=true, cookieless permanent mode)"
        return 1
    fi

    # Cookie methods are BONUS paths — verified-valid cookies only (see A).
    if [[ "${COOKIE_STATUS:-}" != "valid" && "${COOKIE_STATUS:-}" != "valid_unverified" ]]; then
        log_warn "  Cookies not verified (${COOKIE_STATUS:-missing}), skipping"
        return 1
    fi
    
    local live_start_flag="--live-from-start"
    [[ "$CUSTOM_DURATION_MODE" == "true" ]] && live_start_flag=""
    
    timeout "${MAX_RECORD_DURATION:-18000}" yt-dlp \
        --socket-timeout "${YTDLP_SOCKET_TIMEOUT:-30}" --retries "${YTDLP_RETRIES:-10}" --fragment-retries "${YTDLP_FRAGMENT_RETRIES:-10}" \
        --cookies "$COOKIES_FILE" \
        --extractor-args "youtube:player_client=tv_embedded" \
        --user-agent "$user_agent" \
        --no-part \
        --no-continue \
        --no-check-certificates \
        $live_start_flag \
        --concurrent-fragments "${CONCURRENT_FRAGMENTS:-4}" \
        --fixup never \
        -f "bestvideo[height<=1080][ext=mp4]+bestaudio[ext=m4a]/bestvideo[height<=1080]+bestaudio/best[height<=1080]/best" \
        --merge-output-format mp4 \
        -o "$output_file" \
        "$video_url" 2>&1 | tail -5
    
    local status=${PIPESTATUS[0]}
    [[ "$status" == "124" ]] && return 0
    return "$status"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  RECORDING METHOD C: mediaconnect Player (No Cookies)
#  Newer YouTube client, no PO token required (unlike ios)
# ═══════════════════════════════════════════════════════════════════════════════

record_method_c() {
    local video_url="$1"
    local output_file="$2"
    
    log_info "  Method C: mediaconnect player (no cookies)"
    
    local live_start_flag="--live-from-start"
    [[ "$CUSTOM_DURATION_MODE" == "true" ]] && live_start_flag=""
    
    timeout "${MAX_RECORD_DURATION:-18000}" yt-dlp \
        --socket-timeout "${YTDLP_SOCKET_TIMEOUT:-30}" --retries "${YTDLP_RETRIES:-10}" --fragment-retries "${YTDLP_FRAGMENT_RETRIES:-10}" \
        --extractor-args "youtube:player_client=mediaconnect" \
        --no-part \
        --no-continue \
        --no-check-certificates \
        $live_start_flag \
        --concurrent-fragments "${CONCURRENT_FRAGMENTS:-4}" \
        --fixup never \
        -f "bestvideo[height<=1080]+bestaudio/best[height<=1080]/best" \
        --merge-output-format mp4 \
        -o "$output_file" \
        "$video_url" 2>&1 | tail -5
    
    local status=${PIPESTATUS[0]}
    [[ "$status" == "124" ]] && return 0
    return "$status"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  RECORDING METHOD D: Android VR Player (PROVEN WORKING)
#  Bypasses n-challenge entirely, most reliable as of May 2026
# ═══════════════════════════════════════════════════════════════════════════════

record_method_d() {
    local video_url="$1"
    local output_file="$2"
    
    log_info "  Method D: Android VR player (cookieless 1080p, primary)"
    
    local live_start_flag="--live-from-start"
    [[ "$CUSTOM_DURATION_MODE" == "true" ]] && live_start_flag=""
    
    # Option C: this primary method is DELIBERATELY COOKIELESS. android_vr returns
    # full 1080p without cookies (verified 2026-06-14), and passing STALE/rotated
    # cookies here can actually make YouTube reject the request. Only attach
    # cookies if they are verified-valid; otherwise run clean cookieless so a bad
    # cookie file can never block a public-stream recording.
    local -a cookies_args=()
    if recording_cookies_allowed; then
        cookies_args=(--cookies "${COOKIES_FILE:-cookies.txt}")
    fi
    
    timeout "${MAX_RECORD_DURATION:-18000}" yt-dlp \
        --socket-timeout "${YTDLP_SOCKET_TIMEOUT:-30}" --retries "${YTDLP_RETRIES:-10}" --fragment-retries "${YTDLP_FRAGMENT_RETRIES:-10}" \
        "${cookies_args[@]}" \
        --extractor-args "youtube:player_client=android_vr" \
        --no-part \
        --no-continue \
        --no-check-certificates \
        $live_start_flag \
        --concurrent-fragments "${CONCURRENT_FRAGMENTS:-4}" \
        --fixup never \
        -f "bestvideo[height<=1080]+bestaudio/best[height<=1080]/best" \
        --merge-output-format mp4 \
        -o "$output_file" \
        "$video_url" 2>&1 | tail -5
    
    local status=${PIPESTATUS[0]}
    [[ "$status" == "124" ]] && return 0
    return "$status"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  RECORDING METHOD E: Mobile Web Player
#  mweb client with mobile user-agent, minimal bot detection
# ═══════════════════════════════════════════════════════════════════════════════

record_method_e() {
    local video_url="$1"
    local output_file="$2"
    local mobile_ua="Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Mobile Safari/537.36"
    
    log_info "  Method E: Mobile web player (mweb)"
    
    local live_start_flag="--live-from-start"
    [[ "$CUSTOM_DURATION_MODE" == "true" ]] && live_start_flag=""
    
    # Cookieless method per design — only attach cookies when verified-valid.
    # A stale/rotated cookie file can make YouTube reject the request and poison
    # the cookieless cascade, so gate on COOKIE_STATUS like D/H/I (see D).
    local -a cookies_args=()
    if recording_cookies_allowed; then
        cookies_args=(--cookies "${COOKIES_FILE:-cookies.txt}")
    fi
    
    timeout "${MAX_RECORD_DURATION:-18000}" yt-dlp \
        --socket-timeout "${YTDLP_SOCKET_TIMEOUT:-30}" --retries "${YTDLP_RETRIES:-10}" --fragment-retries "${YTDLP_FRAGMENT_RETRIES:-10}" \
        "${cookies_args[@]}" \
        --extractor-args "youtube:player_client=mweb" \
        --user-agent "$mobile_ua" \
        --no-part \
        --no-continue \
        --no-check-certificates \
        $live_start_flag \
        --concurrent-fragments "${CONCURRENT_FRAGMENTS:-4}" \
        --fixup never \
        -f "bestvideo[height<=1080]+bestaudio/best[height<=1080]/best" \
        --merge-output-format mp4 \
        -o "$output_file" \
        "$video_url" 2>&1 | tail -5
    
    local status=${PIPESTATUS[0]}
    [[ "$status" == "124" ]] && return 0
    return "$status"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  RECORDING METHOD F: Streamlink (Completely Different Tool)
#  Uses HLS directly, bypasses yt-dlp entirely, different codebase
# ═══════════════════════════════════════════════════════════════════════════════

record_method_f() {
    local video_url="$1"
    local output_file="$2"
    
    log_info "  Method F: Streamlink (HLS direct)"
    
    if ! command -v streamlink &>/dev/null; then
        log_warn "  Method F: streamlink not installed, skipping"
        return 1
    fi
    
    local restart_flag="--hls-live-restart"
    [[ "$CUSTOM_DURATION_MODE" == "true" ]] && restart_flag=""
    
    # Cookieless method per design — only attach cookies when verified-valid
    # (a stale cookie file can poison the cookieless cascade; see method D).
    local -a cookies_args=()
    if recording_cookies_allowed; then
        cookies_args=(--http-cookie-file "${COOKIES_FILE:-cookies.txt}")
    fi
    
    timeout "${MAX_RECORD_DURATION:-18000}" streamlink \
        "${cookies_args[@]}" \
        --output "$output_file" \
        --force \
        --stream-segment-threads 3 \
        $restart_flag \
        "$video_url" "1080p60,1080p,best" 2>&1 | tail -5
    
    local status=${PIPESTATUS[0]}
    [[ "$status" == "124" ]] && return 0
    return "$status"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  RECORDING METHOD G: Plain yt-dlp (Default, No Player Override)
#  Lets yt-dlp auto-select the best client. Most reliable general method.
#  This is what "yt-dlp JSON Dump" detection method uses internally.
# ═══════════════════════════════════════════════════════════════════════════════

record_method_g() {
    local video_url="$1"
    local output_file="$2"
    
    log_info "  Method G: Plain yt-dlp (default auto-select)"
    
    local live_start_flag="--live-from-start"
    [[ "$CUSTOM_DURATION_MODE" == "true" ]] && live_start_flag=""
    
    # Cookieless method per design — only attach cookies when verified-valid.
    # A stale/rotated cookie file can make YouTube reject the request and poison
    # the cookieless cascade, so gate on COOKIE_STATUS like D/H/I (see D).
    local -a cookies_args=()
    if recording_cookies_allowed; then
        cookies_args=(--cookies "${COOKIES_FILE:-cookies.txt}")
    fi
    
    timeout "${MAX_RECORD_DURATION:-18000}" yt-dlp \
        --socket-timeout "${YTDLP_SOCKET_TIMEOUT:-30}" --retries "${YTDLP_RETRIES:-10}" --fragment-retries "${YTDLP_FRAGMENT_RETRIES:-10}" \
        "${cookies_args[@]}" \
        --no-part \
        --no-continue \
        --no-check-certificates \
        $live_start_flag \
        --concurrent-fragments "${CONCURRENT_FRAGMENTS:-4}" \
        --fixup never \
        -f "bestvideo[height<=1080][ext=mp4]+bestaudio[ext=m4a]/bestvideo[height<=1080]+bestaudio/best[height<=1080]/best" \
        --merge-output-format mp4 \
        -o "$output_file" \
        "$video_url" 2>&1 | tail -5
    
    local status=${PIPESTATUS[0]}
    [[ "$status" == "124" ]] && return 0
    return "$status"
}


# ═══════════════════════════════════════════════════════════════════════════════
#  RECORDING METHODS L/M/N: yt-dlp's new default clients (added 2026-12-22)
#  Additive only — every pre-existing method (incl. C mediaconnect and
#  B tv_embedded) stays exactly as it was. Hybrid stays hybrid:
#    L tv_samsung  — new logged-out default client, truly cookieless
#    M visionos    — new logged-out default client, truly cookieless
#    N cookies + tv_downgraded,web — new logged-in default pair, cookie-gated
#    exactly like A/B (skipped in pure cookieless mode / unverified cookies)
# ═══════════════════════════════════════════════════════════════════════════════

record_method_l() {
    local video_url="$1"
    local output_file="$2"

    log_info "  Method L: TV Samsung player (cookieless, new yt-dlp default)"

    local live_start_flag="--live-from-start"
    [[ "$CUSTOM_DURATION_MODE" == "true" ]] && live_start_flag=""

    timeout "${MAX_RECORD_DURATION:-18000}" yt-dlp \
        --socket-timeout "${YTDLP_SOCKET_TIMEOUT:-30}" --retries "${YTDLP_RETRIES:-10}" --fragment-retries "${YTDLP_FRAGMENT_RETRIES:-10}" \
        --extractor-args "youtube:player_client=tv_samsung" \
        --no-part \
        --no-continue \
        --no-check-certificates \
        $live_start_flag \
        --concurrent-fragments "${CONCURRENT_FRAGMENTS:-4}" \
        --fixup never \
        -f "bestvideo[height<=1080]+bestaudio/best[height<=1080]/best" \
        --merge-output-format mp4 \
        -o "$output_file" \
        "$video_url" 2>&1 | tail -5

    local status=${PIPESTATUS[0]}
    [[ "$status" == "124" ]] && return 0
    return "$status"
}

record_method_m() {
    local video_url="$1"
    local output_file="$2"

    log_info "  Method M: visionOS player (cookieless, new yt-dlp default)"

    local live_start_flag="--live-from-start"
    [[ "$CUSTOM_DURATION_MODE" == "true" ]] && live_start_flag=""

    timeout "${MAX_RECORD_DURATION:-18000}" yt-dlp \
        --socket-timeout "${YTDLP_SOCKET_TIMEOUT:-30}" --retries "${YTDLP_RETRIES:-10}" --fragment-retries "${YTDLP_FRAGMENT_RETRIES:-10}" \
        --extractor-args "youtube:player_client=visionos" \
        --no-part \
        --no-continue \
        --no-check-certificates \
        $live_start_flag \
        --concurrent-fragments "${CONCURRENT_FRAGMENTS:-4}" \
        --fixup never \
        -f "bestvideo[height<=1080]+bestaudio/best[height<=1080]/best" \
        --merge-output-format mp4 \
        -o "$output_file" \
        "$video_url" 2>&1 | tail -5

    local status=${PIPESTATUS[0]}
    [[ "$status" == "124" ]] && return 0
    return "$status"
}

record_method_n() {
    local video_url="$1"
    local output_file="$2"
    local user_agent
    user_agent=$(rotate_user_agent)

    log_info "  Method N: Cookies + tv_downgraded/web players (new yt-dlp logged-in default)"

    # Permanent cookieless mode for public streams (same contract as A/B)
    if [[ "${PUBLIC_STREAM_ONLY:-false}" == "true" ]]; then
        log_info "  Method N: Skipped (PUBLIC_STREAM_ONLY=true, cookieless permanent mode)"
        return 1
    fi

    # Cookie methods are BONUS paths — verified-valid cookies only (see A).
    if [[ "${COOKIE_STATUS:-}" != "valid" && "${COOKIE_STATUS:-}" != "valid_unverified" ]]; then
        log_warn "  Cookies not verified (${COOKIE_STATUS:-missing}), skipping"
        return 1
    fi

    local live_start_flag="--live-from-start"
    [[ "$CUSTOM_DURATION_MODE" == "true" ]] && live_start_flag=""

    timeout "${MAX_RECORD_DURATION:-18000}" yt-dlp \
        --socket-timeout "${YTDLP_SOCKET_TIMEOUT:-30}" --retries "${YTDLP_RETRIES:-10}" --fragment-retries "${YTDLP_FRAGMENT_RETRIES:-10}" \
        --cookies "$COOKIES_FILE" \
        --extractor-args "youtube:player_client=tv_downgraded,web" \
        --user-agent "$user_agent" \
        --no-part \
        --no-continue \
        --no-check-certificates \
        $live_start_flag \
        --concurrent-fragments "${CONCURRENT_FRAGMENTS:-4}" \
        --fixup never \
        -f "bestvideo[height<=1080][ext=mp4]+bestaudio[ext=m4a]/bestvideo[height<=1080]+bestaudio/best[height<=1080]/best" \
        --merge-output-format mp4 \
        -o "$output_file" \
        "$video_url" 2>&1 | tail -5

    local status=${PIPESTATUS[0]}
    [[ "$status" == "124" ]] && return 0
    return "$status"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  FILE VALIDATOR, Check if recorded file is valid
# ═══════════════════════════════════════════════════════════════════════════════

validate_recorded_file() {
    local output_base="$1"
    local min_size="${MIN_FILE_SIZE_KB:-100}"
    local min_bytes=$(( min_size * 1024 ))
    
    # Search for any output file (yt-dlp may add extensions)
    local found_file=""
    local extensions=("mp4" "webm" "mkv" "ts" "m4a" "flv" "part")
    
    # First check the exact file
    if [[ -f "$output_base" ]]; then
        local size
        size=$(get_file_size "$output_base")
        if (( size >= min_bytes )); then
            found_file="$output_base"
        else
            log_warn "  File too small ($(format_size "$size")), preserved (H4): $output_base" >&2
        fi
    fi
    
    # Check with various extensions
    if [[ -z "$found_file" ]]; then
        for ext in "${extensions[@]}"; do
            local check_file="${output_base%.mp4}.${ext}"
            [[ "$check_file" == "$output_base" ]] && continue
            
            if [[ -f "$check_file" ]]; then
                local size
                size=$(get_file_size "$check_file")
                if (( size >= min_bytes )); then
                    found_file="$check_file"
                    break
                else
                    log_warn "  File too small ($(format_size "$size")), preserved (H4): $check_file" >&2
                fi
            fi
        done
    fi
    
    # Also check for files in the same directory matching the pattern
    if [[ -z "$found_file" ]]; then
        local dir
        dir=$(dirname "$output_base")
        local base
        base=$(basename "$output_base" .mp4)
        
        while IFS= read -r f; do
            if [[ -f "$f" ]]; then
                local size
                size=$(get_file_size "$f")
                if (( size >= min_bytes )); then
                    found_file="$f"
                    break
                fi
            fi
        done < <(find "$dir" -maxdepth 1 -name "${base}*" -type f 2>/dev/null | sort -r)
    fi
    
    if [[ -n "$found_file" ]]; then
        # Strict content gate (ffprobe present): size alone passes truncated
        # or zero-filled segments. Without ffprobe, keep the size gate so
        # minimal environments still record.
        if command -v ffprobe &>/dev/null; then
            if ! is_valid_video "$found_file" "$min_bytes"; then
                log_warn "  File failed video validation (no video stream or no duration), preserved for salvage (H4): $found_file" >&2
                return 1
            fi
        fi
        local final_size
        final_size=$(get_file_size "$found_file")
        log_ok "  Valid recording found: $(basename "$found_file") ($(format_size "$final_size"))" >&2
        echo "$found_file"
        return 0
    fi
    
    return 1
}

# ═══════════════════════════════════════════════════════════════════════════════
#  RECORDING ATTEMPT, Tries all 7 methods in sequence
# ═══════════════════════════════════════════════════════════════════════════════

# ═══════════════════════════════════════════════════════════════════════════════
# APPEND-ONLY snippet, paste at the END of scripts/record-stream.sh, BEFORE
# the `attempt_recording()` function definition (around line 392). Nothing
# above this line gets touched.
#
# Adds two new recording methods:
#   H: ytarchive, purpose-built YouTube live stream archiver, separate codebase
#   I: streamlink (hardened), independent of yt-dlp, with PoToken-aware retries
#
# Also defines _pot_args(), a helper that returns yt-dlp PoToken provider args
# if the local PoToken provider is running, or empty array otherwise.
# Existing methods can opt-in by adding "" to their yt-dlp call.
# ═══════════════════════════════════════════════════════════════════════════════


# ── PoToken provider helper ─────────────────────────────────────────────────
# Returns extractor-args that route yt-dlp through the local bgutil PoToken
# HTTP service if it is reachable. Safe to call when the service isn't running
#, it returns an empty array and yt-dlp behaves exactly as before.
_pot_args() {
    local -n _out=$1
    _out=()
    # Check multiple times with longer timeout
    for _ in 1 2; do
        if curl -fsS --max-time 3 "http://127.0.0.1:4416/ping" >/dev/null 2>&1; then
            _out=(--extractor-args "youtube:pot_provider=http://127.0.0.1:4416")
            return
        fi
        sleep 1
    done
}


# ═══════════════════════════════════════════════════════════════════════════════
#  RECORDING METHOD H: ytarchive (PURPOSE-BUILT FOR YOUTUBE LIVE)
#  Independent Go binary, not yt-dlp. Holds the live connection through ad
#  rolls, handles fragment re-fetch, and uses its own client signature.
#  Most reliable single tool for live streams as of 2026.
# ═══════════════════════════════════════════════════════════════════════════════

record_method_h() {
    local video_url="$1"
    local output_file="$2"

    log_info "  Method H: ytarchive (cookieless, purpose-built for live)"

    if ! command -v ytarchive &>/dev/null; then
        log_warn "  Method H: ytarchive not installed, skipping"
        return 1
    fi

    # ytarchive writes to <output>.<ext>, so strip the .mp4 we were given
    local base="${output_file%.mp4}"

    # Optional cookies, only if verified valid (matches method D's logic)
    local -a cookies_args=()
    if recording_cookies_allowed; then
        cookies_args=(-c "${COOKIES_FILE:-cookies.txt}")
    fi

    local wait_flag="--wait"
    [[ "$CUSTOM_DURATION_MODE" == "true" ]] && wait_flag=""

    timeout "${MAX_RECORD_DURATION:-18000}" ytarchive \
        "${cookies_args[@]}" \
        --threads 4 \
        --merge \
        --no-frag-files \
        --retry-stream 30 \
        $wait_flag \
        --output "$base" \
        "$video_url" best 2>&1 | tail -10

    local status=${PIPESTATUS[0]}
    [[ "$status" == "124" ]] && return 0

    # Salvage (2026-12-24 incident): ytarchive downloaded the whole stream
    # but its final ffmpeg mux failed after the stream went private, leaving
    # separate audio/video .ts tracks and a 0-byte segment. Mux those tracks
    # ourselves instead of discarding a complete recording.
    if [[ ! -s "$output_file" ]]; then
        local vid="" aud="" f kinds
        for f in "${base}"*.ts "${base}"*.mp4 "${base}"*.mkv "${base}"*.webm; do
            [[ -f "$f" && -s "$f" && "$f" != "$output_file" ]] || continue
            kinds=$(ffprobe -v error -show_entries stream=codec_type -of csv=p=0 "$f" 2>/dev/null | sort -u | tr '\n' ' ')
            if [[ "$kinds" == *"video"* && "$kinds" == *"audio"* ]]; then
                vid="$f"; aud=""; break
            elif [[ "$kinds" == *"video"* ]]; then
                [[ -z "$vid" || $(stat -c %s "$f") -gt $(stat -c %s "$vid") ]] && vid="$f"
            elif [[ "$kinds" == *"audio"* ]]; then
                [[ -z "$aud" || $(stat -c %s "$f") -gt $(stat -c %s "$aud") ]] && aud="$f"
            fi
        done
        if [[ -n "$vid" && -n "$aud" ]]; then
            log_warn "  Method H: ytarchive mux failed, salvaging separate tracks"
            ffmpeg -y -v error -i "$vid" -i "$aud" -c copy -movflags +faststart "${output_file}.salvage.mp4" \
                && mv "${output_file}.salvage.mp4" "$output_file" && return 0
        elif [[ -n "$vid" ]]; then
            log_warn "  Method H: salvaging ytarchive video track"
            ffmpeg -y -v error -i "$vid" -c copy -movflags +faststart "${output_file}.salvage.mp4" \
                && mv "${output_file}.salvage.mp4" "$output_file" && return 0
        fi
    fi

    # ytarchive sometimes writes to <base>.mp4 directly, sometimes to
    # <base>.f<itag>.mp4, try to find what it actually produced.
    if [[ ! -f "$output_file" ]]; then
        # ytarchive writes to <base>.<ext>; pick the newest valid media file.
        local produced="" produced_time=0 f f_time
        for f in "${base}".*.mp4 "${base}".*.mkv "${base}".*.ts "${base}".*.webm; do
            [[ -f "$f" ]] || continue
            f_time=$(stat -c %Y "$f" 2>/dev/null || echo 0)
            if (( f_time >= produced_time )); then
                produced_time=$f_time
                produced="$f"
            fi
        done
        [[ -n "$produced" && -f "$produced" ]] && mv "$produced" "$output_file"
    fi

    return "$status"
}


# ═══════════════════════════════════════════════════════════════════════════════
#  RECORDING METHOD I: streamlink (HARDENED, DIFFERENT FROM EXISTING METHOD F)
#  Independent of yt-dlp. Hardened retry flags to survive longer outages, and
#  uses ffmpeg for the final mux so we get a clean MP4 with faststart.
#  Method F already uses streamlink but with default flags, this is the
#  "give it everything" variant for when F's defaults aren't enough.
# ═══════════════════════════════════════════════════════════════════════════════

record_method_i() {
    local video_url="$1"
    local output_file="$2"

    log_info "  Method I: streamlink (hardened retry, independent codebase)"

    if ! command -v streamlink &>/dev/null; then
        log_warn "  Method I: streamlink not installed, skipping"
        return 1
    fi

    local -a cookies_args=()
    if recording_cookies_allowed; then
        cookies_args=(--http-cookie-file "${COOKIES_FILE:-cookies.txt}")
    fi

    local restart_flag="--hls-live-restart"
    [[ "$CUSTOM_DURATION_MODE" == "true" ]] && restart_flag=""

    timeout "${MAX_RECORD_DURATION:-18000}" streamlink \
        "${cookies_args[@]}" \
        $restart_flag \
        --stream-segment-threads 4 \
        --hls-playlist-reload-attempts 10 \
        --hls-playlist-reload-time 2 \
        --stream-segment-attempts 10 \
        --stream-segment-timeout 30 \
        --retry-streams 5 \
        --retry-max 10 \
        --retry-open 3 \
        --stream-timeout 60 \
        --ffmpeg-fout mp4 \
        --ffmpeg-copyts \
        -o "$output_file" \
        --force \
        "$video_url" "1080p60,1080p,best" 2>&1 | tail -10

    local status=${PIPESTATUS[0]}
    [[ "$status" == "124" ]] && return 0
    return "$status"
}

# v4: RECORDING METHOD J, ffmpeg HLS direct (independent path)
# Resolves the HLS manifest URL via yt-dlp --get-url, then hands it to ffmpeg.
# Catches cases where yt-dlp internal downloader hits n-challenge but ffmpeg
# can still read the manifest.
record_method_j() {
  local video_url="$1"
  local output_file="$2"

  log_info " Method J: ffmpeg HLS direct (independent path)"

  if ! command -v ffmpeg &>/dev/null; then
    log_warn " Method J: ffmpeg not installed, skipping"
    return 1
  fi

  local err_log="${RECORD_DIR}/method_logs/last_err.log"
  # yt-dlp -g prints ONE URL per line: a single muxed/HLS URL, or separate
  # video+audio URLs for split manifests. head -1 silently dropped the audio
  # track (video-only MP4s) — feed every URL to ffmpeg instead.
  local manifest_raw
  manifest_raw=$(timeout 60 yt-dlp \
      --socket-timeout "${YTDLP_SOCKET_TIMEOUT:-30}" --retries "${YTDLP_RETRIES:-10}" --fragment-retries "${YTDLP_FRAGMENT_RETRIES:-10}" \
    --no-download \
    --no-playlist \
    --no-warnings \
    --quiet \
    -f "best[height<=1080]/best" \
    -g \
    "${video_url}" 2>"${err_log}") || {
    local resolve_status=$?
    local err
    err=$(tail -3 "${err_log}" 2>/dev/null)
    _log_method_failure "Method J" "$resolve_status" "$video_url" "$output_file" "${err}"
    log_warn " Method J: could not resolve manifest URL"
    return 1
  }

  local manifest_urls=()
  mapfile -t manifest_urls <<< "$manifest_raw"
  # Drop blank lines (trailing newline yields a phantom empty element).
  local _m tmp_urls=()
  for _m in ${manifest_urls[@]+"${manifest_urls[@]}"}; do
      [[ -n "$_m" ]] && tmp_urls+=("$_m")
  done
  manifest_urls=(${tmp_urls[@]+"${tmp_urls[@]}"})

  if (( ${#manifest_urls[@]} == 0 )); then
    _log_method_failure "Method J" "empty-manifest" "$video_url" "$output_file" "yt-dlp -g returned empty"
    log_warn " Method J: empty manifest URL"
    return 1
  fi

  local ffmpeg_inputs=() ffmpeg_maps=()
  if (( ${#manifest_urls[@]} == 1 )); then
    ffmpeg_inputs=(-i "${manifest_urls[0]}")
  else
    log_info " Method J: split manifest (${#manifest_urls[@]} URLs), mapping video+audio"
    ffmpeg_inputs=(-i "${manifest_urls[0]}" -i "${manifest_urls[1]}")
    ffmpeg_maps=(-map 0:v:0 -map 1:a:0)
  fi

  log_info " Method J: manifest = ${manifest_urls[0]:0:80}..."

  timeout "${MAX_RECORD_DURATION:-18000}" ffmpeg -y \
    "${ffmpeg_inputs[@]}" \
    ${ffmpeg_maps[@]+"${ffmpeg_maps[@]}"} \
    -c copy \
    -f mp4 \
    -movflags +faststart \
    "$output_file" 2>&1 | tail -5

  local status=${PIPESTATUS[0]}
  if [[ "$status" != "0" && "$status" != "124" ]]; then
    _log_method_failure "Method J" "$status" "$video_url" "$output_file" "ffmpeg returned non-zero"
  fi
  [[ "$status" == "124" ]] && return 0
  return "$status"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  RECORDING METHOD K: REAL BROWSER (SeleniumBase Pure CDP by default)
#
#  CDP opens a fresh guest Chrome, reads the anonymous player response, and
#  records HLS/DASH/muxed/video+audio URLs directly with ffmpeg. It exports no
#  cookie jar, invokes no yt-dlp cookie handoff, and loads no account profile.
#  Legacy BROWSER_MODE=uc is opt-in and retains the old jar/yt-dlp path.
#  See BROWSER_MODE / BROWSER_ASSIST in scripts/browser-session.sh.
# ═══════════════════════════════════════════════════════════════════════════════

# _record_from_manifest <label> <output_file> <user_agent> <ffmpeg layout> <inputs...>
#   layout = "single"  → one muxed/HLS/DASH URL
#   layout = "split"   → video URL + audio URL (two -i, mapped together)
_record_from_manifest() {
    local label="$1"
    local output_file="$2"
    local user_agent="$3"
    local layout="$4"
    shift 4
    local -a inputs=("$@")

    if (( ${#inputs[@]} == 0 )); then
        _log_method_failure "Method K (${label})" "no-manifest" "" "$output_file" "no URL captured from browser"
        return 1
    fi

    local -a maps=()
    [[ "$layout" == "split" ]] && maps=(-map 0:v:0 -map 1:a:0)

    local -a ua_args=() duration_args=()
    [[ -n "$user_agent" ]] && ua_args=(-user_agent "$user_agent")
    if [[ "${RECORD_CAPTURE_SECONDS:-0}" =~ ^[1-9][0-9]*$ ]]; then
        duration_args=(-t "$RECORD_CAPTURE_SECONDS")
    fi

    log_info "  Method K: ffmpeg direct from browser manifest (${label}; no cookie file)"
    timeout --kill-after=10 "${MAX_RECORD_DURATION:-18000}" ffmpeg -y -nostdin \
        "${ua_args[@]}" \
        -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 5 \
        -rw_timeout 15000000 \
        "${inputs[@]}" \
        ${maps[@]+"${maps[@]}"} \
        "${duration_args[@]}" \
        -c copy \
        -f mp4 \
        -movflags +faststart \
        "$output_file" 2>&1 | tail -5

    local status=${PIPESTATUS[0]}
    if [[ "$status" != "0" && "$status" != "124" ]]; then
        _log_method_failure "Method K (${label})" "$status" "" "$output_file" "ffmpeg returned non-zero"
    fi
    [[ "$status" == "124" ]] && return 0
    return "$status"
}

_record_browser_manifests() {
    local output_file="$1" ua="$2"
    command -v ffmpeg >/dev/null 2>&1 || return 1
    local hls dash vurl aurl muxed
    hls=$(browser_session_jq hls_manifest_url)
    dash=$(browser_session_jq dash_manifest_url)
    vurl=$(browser_session_jq video_url)
    aurl=$(browser_session_jq audio_url)
    muxed=$(browser_session_jq muxed_url)
    if [[ -n "$hls" ]]; then
        # In-page app-client manifests must be fetched with that app's UA.
        local hls_ua
        hls_ua=$(browser_session_jq hls_user_agent)
        local -a hls_start_args=()
        [[ "${METHOD_K_LIVE_FROM_START:-false}" == "true" ]] && hls_start_args=(-live_start_index 0)
        _record_from_manifest "HLS manifest" "$output_file" "${hls_ua:-$ua}" single ${hls_start_args[@]+"${hls_start_args[@]}"} -seg_max_retry 10 -m3u8_hold_counters 20 -i "$hls" && return 0
    fi
    if [[ -n "$dash" ]]; then
        _record_from_manifest "DASH manifest" "$output_file" "$ua" single -i "$dash" && return 0
    fi
    if [[ -n "$vurl" && -n "$aurl" ]]; then
        _record_from_manifest "video+audio streams" "$output_file" "$ua" split -i "$vurl" -i "$aurl" && return 0
    fi
    if [[ -n "$muxed" ]]; then
        _record_from_manifest "muxed stream" "$output_file" "$ua" single -i "$muxed" && return 0
    fi
    # A video-only adaptive stream is not a successful recording.
    return 1
}

# Returns 0 when background live-chat capture is still running and received
# updates within max_age_sec (default 120s) — strong proof the stream is live
# even when HTTP probes hit a WARP bot wall.
_chat_is_actively_growing() {
    local chat_jsonl="${1:-${RECORD_DIR:-/tmp/stream-recorder}/chat.raw.jsonl}"
    local chat_raw="${2:-${RECORD_DIR:-/tmp/stream-recorder}/chat.raw.json}"
    local chat_pid="${3:-}"
    local max_age="${4:-120}"
    [[ -n "$chat_pid" ]] && kill -0 "$chat_pid" 2>/dev/null || return 1
    local now mtime f
    now=$(date +%s)
    for f in "$chat_jsonl" "$chat_raw"; do
        [[ -s "$f" ]] || continue
        mtime=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null || echo 0)
        if (( now - mtime <= max_age )); then
            return 0
        fi
    done
    return 1
}

# Continuous Method K (2026-11-23, hardened 2026-12-13). Through WARP, googlevideo
# drops a live HLS session after ~40-90s or ~18m (segments start 403ing as the
# WARP egress IP shifts), and ffmpeg exits with a short file. Keep capturing
# fresh in-page manifests until the stream is CONFIRMED ended (or time budget
# is spent), and re-encode-concat if lossless concat rejects mismatched parts.
_record_k_continuous() {
    local output_file="$1" ua="$2" video_url="$3" vid="$4"
    local budget="${MAX_RECORD_DURATION:-18000}"
    local deadline=$(( $(date +%s) + budget ))
    local parts_dir="${output_file%.*}_kparts"
    mkdir -p "$parts_dir"
    local -a parts=()
    local n=0 fails=0 remaining part need_remint=false
    while :; do
        remaining=$(( deadline - $(date +%s) ))
        (( n > 0 && remaining < 20 )) && break
        (( remaining < 1 )) && remaining=1

        if [[ "$need_remint" == "true" ]]; then
            BROWSER_SESSION_MAX_AGE=0 browser_mint_session "$video_url" >/dev/null 2>&1 || true
            local b_blocked b_vid b_live
            b_blocked=$(browser_session_jq blocked 2>/dev/null || echo "")
            b_vid=$(browser_session_jq video_id 2>/dev/null || echo "")
            b_live=$(browser_session_jq is_live 2>/dev/null || echo "")
            if [[ "$b_blocked" != "true" && "$b_vid" == "$vid" && "$b_live" == "false" ]] \
                && ! _chat_is_actively_growing "" "" "${LIVE_CHAT_PID:-}"; then
                log_info "  Method K: browser player confirmed stream ended, finishing"
                break
            fi
            ua="${BROWSER_UA:-$ua}"
        fi

        part="${parts_dir}/part_$(printf '%03d' "$n").mp4"
        local k_from_start="false"
        (( n == 0 )) && [[ "${CUSTOM_DURATION_MODE:-false}" != "true" ]] && k_from_start="true"
        ( export MAX_RECORD_DURATION="$remaining" METHOD_K_LIVE_FROM_START="$k_from_start"; _record_browser_manifests "$part" "$ua" ) || true
        if is_valid_video "$part" 51200; then
            parts+=("$part"); fails=0
            log_info "  Method K: part $((n + 1)) saved ($(format_size "$(get_file_size "$part")"))"
        else
            # H4: keep the invalid part for salvage/artifact, never delete.
            (( ++fails ))
        fi
        (( ++n ))
        [[ "${CUSTOM_DURATION_MODE:-false}" == "true" ]] && break
        remaining=$(( deadline - $(date +%s) ))
        (( remaining < 20 )) && break
        (( fails >= 6 )) && { log_warn "  Method K: 6 empty reconnects in a row, stopping"; break; }
        if ! is_stream_still_live "$vid" && ! _chat_is_actively_growing "" "" "${LIVE_CHAT_PID:-}"; then
            # Do not trust a single HTTP/WARP negative: verify via browser session on reconnect.
            log_info "  Method K: HTTP liveness inconclusive, probing fresh browser session before stopping..."
        else
            log_info "  Method K: stream dropped, reconnecting with a fresh browser manifest..."
        fi
        need_remint=true
        (( fails > 0 )) && sleep 5
    done
    (( ${#parts[@]} == 0 )) && return 1
    if (( ${#parts[@]} == 1 )); then
        cp -f "${parts[0]}" "$output_file"
    else
        local list="${parts_dir}/list.txt"; : > "$list"
        local p; for p in "${parts[@]}"; do printf "file '%s'\n" "$p" >> "$list"; done
        if ffmpeg -y -nostdin -loglevel error -f concat -safe 0 -i "$list" -c copy \
                -movflags +faststart "$output_file"; then
            log_ok "  Method K: stitched ${#parts[@]} parts cleanly (lossless)"
        elif ffmpeg -y -nostdin -loglevel error -f concat -safe 0 -i "$list" \
                -c:v libx264 -crf "${REENCODE_CRF:-18}" -preset veryfast \
                -c:a aac -b:a "${REENCODE_AUDIO_BITRATE:-192k}" \
                -movflags +faststart "$output_file"; then
            log_ok "  Method K: stitched ${#parts[@]} parts cleanly (re-encoded)"
        else
            log_warn "  Method K: concat failed, keeping the longest part (all parts preserved, H4)"
            cp -f "$(ls -S "${parts[@]}" | head -1)" "$output_file"
        fi
    fi
    # H4: parts_dir kept until cleanup/artifact; never deleted here.
    return 0
}

record_method_k() {
    local video_url="$1"
    local output_file="$2"

    log_info "  Method K: real-browser session (SeleniumBase $(browser_mode), no login)"

    if [[ "$(browser_assist_mode)" == "off" ]]; then
        log_info "  Method K: Skipped (BROWSER_ASSIST=off)"
        return 1
    fi

    local vid="${STREAM_VIDEO_ID:-}"
    [[ -z "$vid" ]] && vid=$(browser_video_id_from_url "$video_url")
    if [[ -z "$vid" ]]; then
        log_warn "  Method K: no video id, skipping"
        return 1
    fi

    # ── 1. Capture anonymous player facts. CDP never upgrades COOKIES_FILE. ──
    if ! browser_mint_session "$video_url"; then
        log_warn "  Method K: no browser session captured"
        return 1
    fi

    local ua="${BROWSER_UA:-}"
    [[ -z "$ua" ]] && ua=$(rotate_user_agent)

    if [[ "$(browser_mode)" == "cdp" ]]; then
        # Pure CDP path: browser -> player URL -> ffmpeg. No yt-dlp extraction,
        # no --cookies, no --http-cookie-file, and no persistent browser profile.
        if _record_k_continuous "$output_file" "$ua" "$video_url" "$vid"; then
            return 0
        fi
        log_warn "  Method K: CDP capture had no playable video+audio/manifest path"
        return 1
    fi

    # ── Legacy UC mode only: yt-dlp with the jar minted by the browser ────
    if command -v yt-dlp >/dev/null 2>&1 && [[ -s "${BROWSER_COOKIES_FILE:-}" ]]; then
        log_info "  Method K: yt-dlp with the fresh browser jar"
        local live_start_flag="--live-from-start"
        [[ "$CUSTOM_DURATION_MODE" == "true" ]] && live_start_flag=""
        local -a pot=()
        if declare -F _pot_args >/dev/null 2>&1; then
            _pot_args pot || true
        fi

        local rc=0
        timeout "${MAX_RECORD_DURATION:-18000}" yt-dlp \
            --socket-timeout "${YTDLP_SOCKET_TIMEOUT:-30}" --retries "${YTDLP_RETRIES:-10}" --fragment-retries "${YTDLP_FRAGMENT_RETRIES:-10}" \
            --cookies "$BROWSER_COOKIES_FILE" \
            --user-agent "$ua" \
            ${pot[@]+"${pot[@]}"} \
            --extractor-args "youtube:player_client=web_safari,web,default" \
            --no-part \
            --no-continue \
            --no-check-certificates \
            $live_start_flag \
            --concurrent-fragments "${CONCURRENT_FRAGMENTS:-4}" \
            --fixup never \
            -f "bestvideo[height<=1080][ext=mp4]+bestaudio[ext=m4a]/bestvideo[height<=1080]+bestaudio/best[height<=1080]/best" \
            --merge-output-format mp4 \
            -o "$output_file" \
            "$video_url" 2>&1 | tail -5 || rc=$?

        [[ "$rc" == "124" ]] && return 0
    fi

    # Legacy UC fallback: direct player URLs if the jar handoff did not work.
    if _record_browser_manifests "$output_file" "$ua"; then
        return 0
    fi
    log_warn "  Method K: browser captured no playable video+audio/manifest URL"
    return 1
}

# ── C4 stall supervisor ─────────────────────────────────────────────────────
# A hung method must not hold the whole night: each method gets only the
# REMAINING wall-clock budget, and if its output stops growing for
# RECORD_STALL_SEC (default 120s) after capture has started, the method's
# process tree is killed, the partial segment is preserved for validation,
# and the cascade falls through to the next method. Startup (extraction /
# browser mint, which legitimately writes nothing for a while) gets the
# longer RECORD_STALL_STARTUP_SEC grace (default 300s; Method K mint alone
# may take 240s).
_record_remaining_budget() {
    local now remaining
    now=$(date +%s)
    if [[ "${RECORD_DEADLINE_EPOCH:-}" =~ ^[0-9]+$ ]]; then
        remaining=$(( RECORD_DEADLINE_EPOCH - now ))
    else
        remaining="${MAX_RECORD_DURATION:-18000}"
    fi
    [[ "$remaining" =~ ^-?[0-9]+$ ]] || remaining=0
    (( remaining < 0 )) && remaining=0
    echo "$remaining"
}

_record_output_bytes() {
    local output_file="$1" base total=0 f sz
    base=$(basename "${output_file%.mp4}")
    [[ -d "${SEGMENTS_DIR:-}" ]] || { echo 0; return 0; }
    while IFS= read -r -d '' f; do
        sz=$(stat -c %s "$f" 2>/dev/null || echo 0)
        [[ "$sz" =~ ^[0-9]+$ ]] && total=$(( total + sz ))
    done < <(find "$SEGMENTS_DIR" -type f -path "*${base}*" -print0 2>/dev/null)
    echo "$total"
}

# H6: free space (GB, integer) on the recording filesystem. df -Pk is
# POSIX-portable; unverifiable reads as plenty so a df hiccup never kills
# a healthy capture.
_disk_free_gb() {
    local kb
    kb=$(df -Pk "${SEGMENTS_DIR:-${RECORD_DIR:-/tmp}}" 2>/dev/null | awk 'NR==2 {print $4}')
    [[ "$kb" =~ ^[0-9]+$ ]] || { echo 9999; return 0; }
    echo $(( kb / 1048576 ))
}

_disk_low_marker() { echo "${RECORD_DIR:-/tmp/stream-recorder}/.disk_low_stop"; }

_kill_process_tree() {
    local pid="$1" sig="${2:-TERM}" child
    if command -v pgrep >/dev/null 2>&1; then
        for child in $(pgrep -P "$pid" 2>/dev/null || true); do
            _kill_process_tree "$child" "$sig"
        done
    fi
    kill -"$sig" "$pid" 2>/dev/null || true
}

# _run_method_supervised <fn> <label> <url> <output> <mlog>
# Returns the method's status, or 124 when stall/budget-killed.
_run_method_supervised() {
    local fn="$1" label="$2" video_url="$3" output_file="$4" mlog="$5"
    local remaining stall_sec startup_sec poll_sec grace_sec
    remaining=$(_record_remaining_budget)
    if (( remaining <= 0 )); then
        log_warn "  Method ${label}: recording budget spent, not starting"
        return 124
    fi
    stall_sec="${RECORD_STALL_SEC:-120}"
    startup_sec="${RECORD_STALL_STARTUP_SEC:-300}"
    poll_sec="${RECORD_STALL_POLL_SEC:-5}"
    grace_sec="${RECORD_STALL_KILL_GRACE_SEC:-10}"
    [[ "$stall_sec" =~ ^[0-9]+$ ]] && (( stall_sec > 0 )) || stall_sec=120
    [[ "$startup_sec" =~ ^[0-9]+$ ]] && (( startup_sec > 0 )) || startup_sec=300
    [[ "$poll_sec" =~ ^[0-9]+$ ]] && (( poll_sec > 0 )) || poll_sec=5
    [[ "$grace_sec" =~ ^[0-9]+$ ]] || grace_sec=10
    # Method K is internally supervised (ffmpeg rw_timeout, remint timeout,
    # part-failure cap, own deadline) and stitches kparts only on exit;
    # stall-killing it mid-remint would strand unstitched parts. The
    # remaining-budget kill above still bounds it.
    if [[ "$fn" == "record_method_k" ]]; then
        stall_sec=0; startup_sec=0
    fi

    mkdir -p "$(dirname "$mlog")" "$SEGMENTS_DIR" 2>/dev/null || true
    : > "$mlog"
    ( export MAX_RECORD_DURATION="$remaining"; "$fn" "$video_url" "$output_file" ) >"$mlog" 2>&1 &
    local pid=$! tail_pid=""
    if command -v tail >/dev/null 2>&1; then
        tail -n +1 -f "$mlog" 2>/dev/null &
        tail_pid=$!
    fi

    local disk_floor_gb="${RECORD_DISK_FLOOR_GB:-2}"
    [[ "$disk_floor_gb" =~ ^[0-9]+$ ]] || disk_floor_gb=2
    local start now last_bytes bytes last_growth started_capture=false killed=""
    start=$(date +%s); last_growth="$start"
    last_bytes=$(_record_output_bytes "$output_file")
    local initial_bytes="$last_bytes" last_poll=0
    while kill -0 "$pid" 2>/dev/null; do
        sleep 0.05
        now=$(date +%s)
        if (( now - last_poll >= poll_sec )); then
            last_poll="$now"
            bytes=$(_record_output_bytes "$output_file")
            if [[ "$bytes" != "$last_bytes" ]]; then
                last_bytes="$bytes"
                last_growth="$now"
                (( bytes > initial_bytes )) && started_capture=true
            fi
            # H6: disk monitor (once per poll). Stop gracefully BEFORE
            # ENOSPC truncates the capture; partial preserved, marker
            # halts cascade + segment loop to finalize what we have.
            if (( disk_floor_gb > 0 )) && (( $(_disk_free_gb) < disk_floor_gb )); then
                killed="disk-low"
                break
            fi
        fi
        if (( now >= ${RECORD_DEADLINE_EPOCH:-0} )) && [[ "${RECORD_DEADLINE_EPOCH:-}" =~ ^[0-9]+$ ]]; then
            killed="budget"
            break
        fi
        if (( stall_sec > 0 )) && [[ "$started_capture" == "true" ]] && (( now - last_growth >= stall_sec )); then
            killed="stall"
            break
        fi
        if (( startup_sec > 0 )) && [[ "$started_capture" != "true" ]] && (( now - start >= startup_sec )); then
            killed="startup-stall"
            break
        fi
    done

    local status=0
    if [[ -n "$killed" ]] && kill -0 "$pid" 2>/dev/null; then
        if [[ "$killed" == "disk-low" ]]; then
            log_warn "  Method ${label}: free disk below ${disk_floor_gb} GB floor, stopping method gracefully (partial preserved, finalizing what we have)"
            mkdir -p "$(dirname "$(_disk_low_marker)")" 2>/dev/null || true
            : > "$(_disk_low_marker)" 2>/dev/null || true
        elif [[ "$killed" == "budget" ]]; then
            log_warn "  Method ${label}: remaining recording budget spent, stopping method (partial preserved)"
        elif [[ -n "${STREAM_VIDEO_ID:-}" ]] && is_stream_still_live "${STREAM_VIDEO_ID}" >/dev/null 2>&1; then
            log_warn "  Method ${label}: no output growth for $(( now - last_growth ))s while stream is LIVE, killing hung method (partial preserved, falling through)"
        else
            log_warn "  Method ${label}: no output growth for $(( now - last_growth ))s, killing hung method (partial preserved, falling through)"
        fi
        _kill_process_tree "$pid" TERM
        local waited=0
        while kill -0 "$pid" 2>/dev/null && (( waited < grace_sec )); do
            sleep 1; waited=$(( waited + 1 ))
        done
        kill -0 "$pid" 2>/dev/null && _kill_process_tree "$pid" KILL
        wait "$pid" 2>/dev/null || true
        status=124
    else
        wait "$pid" 2>/dev/null || status=$?
    fi
    [[ -n "$tail_pid" ]] && { kill "$tail_pid" 2>/dev/null || true; wait "$tail_pid" 2>/dev/null || true; }
    return "$status"
}

attempt_recording() {
    local video_url="$1"
    local attempt_num="$2"
    local output_base
    output_base="${SEGMENTS_DIR}/segment_$(printf '%03d' "$attempt_num").mp4"
    
    # Direct callers (tests/sniper) may not set the deadline record_stream
    # sets; bound this segment by MAX_RECORD_DURATION in that case.
    if [[ ! "${RECORD_DEADLINE_EPOCH:-}" =~ ^[0-9]+$ ]]; then
        RECORD_DEADLINE_EPOCH=$(( $(date +%s) + ${MAX_RECORD_DURATION:-18000} ))
        export RECORD_DEADLINE_EPOCH
    fi
    log_step "Recording segment ${attempt_num} (cap ${MAX_RECORD_SEGMENTS:-50}, budget left $(_record_remaining_budget)s)"
    log_info "  URL: ${video_url}"
    log_info "  Output: ${output_base}"
    
    # ── METHOD ORDER (Option C: cookieless-first reliability) ──────────────
    # Verified 2026-06-14: android_vr + mediaconnect both return FULL 1080p
    # WITHOUT cookies. So we try the proven cookieless methods FIRST, this means
    # stale/expired YouTube cookies can NEVER block a public-stream recording.
    # The cookie-based methods (A/B/N) run only AFTER, as a bonus for the rare
    # members-only / age-restricted stream where cookies are actually required.
    # 2026-12-22: L tv_samsung + M visionos (yt-dlp's new logged-out defaults)
    # added after D, and N cookies+tv_downgraded/web after A/B. Additive only:
    # nothing was removed, mediaconnect/tv_embedded stay in the cascade.

    # Methods are DATA: one row per method, "function-name|display-label".
    # The function name and its label travel together, so the label can never
    # drift from the function it describes. (A previous version kept two
    # parallel arrays that had to stay aligned 1:1; they drifted once and put
    # the wrong tool name in failure logs and the Discord diagnostic dump.)
    # Order of this array IS the cascade order.
    local methods=(
        "record_method_d|D: Android VR (cookieless 1080p)"
        "record_method_l|L: TV Samsung (cookieless, new default)"
        "record_method_m|M: visionOS (cookieless, new default)"
        "record_method_c|C: mediaconnect (cookieless 1080p)"
        "record_method_g|G: Plain yt-dlp (default)"
        "record_method_e|E: Mobile Web"
        "record_method_j|J: ffmpeg HLS direct (independent path)"
        "record_method_h|H: ytarchive (cookieless, purpose-built for live)"
        "record_method_i|I: streamlink hardened (cookieless, independent codebase)"
        "record_method_f|F: Streamlink (HLS, default flags)"
    )

    # Method K = SeleniumBase CDP player capture + direct ffmpeg recording.
    #   BROWSER_ASSIST=first → before everything (CI/config default)
    #   BROWSER_ASSIST=auto  → after the fast cookieless paths
    #   BROWSER_ASSIST=off   → not in the cascade at all
    local k_row="record_method_k|K: Real browser session (SeleniumBase $(browser_mode))"
    case "$(browser_assist_mode)" in
        off) : ;;
        first) methods=("$k_row" ${methods[@]+"${methods[@]}"}) ;;
        *) methods+=("$k_row") ;;
    esac

    # Cookie methods run LAST by default (COOKIES_FIRST=false) after cookieless
    # and Method K, OR FIRST (COOKIES_FIRST=true) ahead of every other method.
    local -a cookie_rows=(
        "record_method_a|A: Cookies+web_creator (bonus)"
        "record_method_b|B: Cookies+tv_embedded (bonus)"
        "record_method_n|N: Cookies+tv_downgraded/web (bonus)"
    )
    if [[ "${COOKIES_FIRST:-false}" == "true" ]]; then
        methods=("${cookie_rows[@]}" ${methods[@]+"${methods[@]}"})
    else
        methods+=("${cookie_rows[@]}")
    fi
    local row fn label
    for row in "${methods[@]}"; do
        if [[ -f "$(_disk_low_marker)" ]]; then
            log_warn "  Disk-low stop marker present; halting method cascade to finalize captured partial (H6)"
            break
        fi
        fn="${row%%|*}"
        label="${row#*|}"
        log_separator
        log_info "  Trying method ${label}..."
        
        # Try the recording method, capturing its output: previously only
        # Method J logged to METHOD_FAILURE_LOG, so A–I failures left the
        # Discord diagnostic dump empty. tee keeps the live console output
        # while saving a per-method transcript for the failure entry below.
        local mlog="${RECORD_DIR}/method_logs/${fn}.log"
        # H4: per-method output filename. Sharing one segment file meant
        # the next method truncated/overwrote the previous method's
        # partial (ffmpeg -y / yt-dlp -o), destroying salvageable capture.
        local method_output="${output_base%.mp4}_${fn#record_method_}.mp4"
        local lines_before=0 lines_after=0 mstatus=0
        lines_before=$(wc -l < "$METHOD_FAILURE_LOG" 2>/dev/null || echo 0)
        _run_method_supervised "$fn" "$label" "$video_url" "$method_output" "$mlog" || mstatus=$?

        # Check if a valid file was produced
        local valid_file
        valid_file=$(validate_recorded_file "$method_output") && {
            log_ok "  ✅ Method ${label} succeeded!"
            RECORDED_FILES+=("$valid_file")
            _note_recording_method_for "$fn" "$label"
            return 0
        }

        # Log this method's failure unless it already logged itself (Method J
        # logs resolve-stage context directly) — the dump must never be empty.
        lines_after=$(wc -l < "$METHOD_FAILURE_LOG" 2>/dev/null || echo 0)
        if (( lines_after == lines_before )); then
            _log_method_failure "$label" "$mstatus" "$video_url" "$method_output" "$(tail -30 "$mlog" 2>/dev/null)"
        fi

        log_warn "  Method ${label}, no valid file produced"
        
        # Small delay between methods
        sleep "${METHOD_RETRY_DELAY:-5}"
    done
    
    log_error "  All ${#methods[@]} methods failed for segment ${attempt_num}"
    return 1
}

# ═══════════════════════════════════════════════════════════════════════════════
#  SEGMENT MERGER, Combine multiple segments into one file
# ═══════════════════════════════════════════════════════════════════════════════

# H4: merged output must cover the summed segment durations (within
# tolerance) before any segment may be deleted. Unverifiable (no
# ffprobe / zero durations) counts as NOT covered: keep the segments.
_merge_covers_segments() {
    local output_file="$1" seg total=0 dur out_dur tol
    command -v ffprobe >/dev/null 2>&1 || return 1
    for seg in "${RECORDED_FILES[@]}"; do
        dur=$(get_video_duration "$seg" 2>/dev/null || echo 0)
        [[ "$dur" =~ ^[0-9]+$ ]] || dur=0
        total=$(( total + dur ))
    done
    out_dur=$(get_video_duration "$output_file" 2>/dev/null || echo 0)
    [[ "$out_dur" =~ ^[0-9]+$ ]] || out_dur=0
    # Tolerance: ~1s integer truncation per segment + 1%, capped 30s.
    tol=$(( ${#RECORDED_FILES[@]} + total / 100 )); (( tol > 30 )) && tol=30
    if (( total > 0 && out_dur + tol >= total )); then
        log_info "  Merge duration verified: output ${out_dur}s vs segments ${total}s"
        return 0
    fi
    log_warn "  Merge duration NOT verified: output ${out_dur}s vs segments ${total}s; segments preserved (H4)"
    return 1
}

merge_segments() {
    local output_file="$1"
    
    if [[ ${#RECORDED_FILES[@]} -eq 0 ]]; then
        log_error "No segments to merge"
        return 1
    fi
    
    if [[ ${#RECORDED_FILES[@]} -eq 1 ]]; then
        log_info "Single segment, copying to output (segment preserved, H4)"
        cp -f "${RECORDED_FILES[0]}" "$output_file"
        return 0
    fi
    
    log_step "Merging ${#RECORDED_FILES[@]} segments..."
    
    # Create concat file for ffmpeg
    local concat_file="${RECORD_DIR}/concat_list.txt"
    : > "$concat_file"
    for segment in "${RECORDED_FILES[@]}"; do
        echo "file '$(realpath "$segment")'" >> "$concat_file"
    done
    
    log_debug "Concat file contents:"
    cat "$concat_file"
    
    # Try lossless concat first
    if ffmpeg -y -f concat -safe 0 -i "$concat_file" \
        -c copy -movflags +faststart \
        "$output_file" 2>/dev/null; then
        if _merge_covers_segments "$output_file"; then
            log_ok "Segments merged successfully (lossless), duration verified"
            for segment in "${RECORDED_FILES[@]}"; do
                rm -f "$segment"
            done
            rm -f "$concat_file"
            return 0
        fi
        log_warn "Merge (lossless) produced a short/unverifiable output; trying next merge, segments preserved (H4)"
    fi
    
    log_warn "Lossless merge failed, trying re-encode merge..."
    
    # Fallback 1: re-encode merge (fast preset keeps multi-hour merges inside upload window)
    if timeout "${MERGE_TIMEOUT_SEC:-1800}" ffmpeg -y -f concat -safe 0 -i "$concat_file" \
        -c:v libx264 -crf "${REENCODE_CRF:-18}" -preset "${REENCODE_PRESET:-veryfast}" \
        -c:a aac -b:a "${REENCODE_AUDIO_BITRATE:-192k}" \
        -movflags +faststart \
        "$output_file" 2>/dev/null; then
        if _merge_covers_segments "$output_file"; then
            log_ok "Segments merged successfully (re-encoded), duration verified"
            for segment in "${RECORDED_FILES[@]}"; do
                rm -f "$segment"
            done
            rm -f "$concat_file"
            return 0
        fi
        log_warn "Merge (re-encoded) produced a short/unverifiable output; trying next merge, segments preserved (H4)"
    fi

    # Fallback 2: filter_complex scale/pad + audio resample for mixed-resolution parts
    log_warn "Demuxer concat failed (likely resolution/codec change), normalizing via filter_complex..."
    local target_res target_w target_h
    target_res=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=s=x:p=0 "${RECORDED_FILES[0]}" 2>/dev/null || echo "1920x1080")
    target_w="${target_res%%x*}"; target_h="${target_res##*x}"
    [[ "$target_w" =~ ^[0-9]+$ && "$target_w" -gt 0 ]] || target_w=1920
    [[ "$target_h" =~ ^[0-9]+$ && "$target_h" -gt 0 ]] || target_h=1080

    local -a fc_inputs=()
    local fc_filter="" fc_pairs="" idx=0
    for segment in "${RECORDED_FILES[@]}"; do
        fc_inputs+=(-i "$segment")
        fc_filter+="[${idx}:v]scale=${target_w}:${target_h}:force_original_aspect_ratio=decrease,pad=${target_w}:${target_h}:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=30,format=yuv420p[v${idx}];"
        fc_filter+="[${idx}:a]aresample=async=1:first_pts=0,aformat=sample_rates=48000:channel_layouts=stereo[a${idx}];"
        fc_pairs+="[v${idx}][a${idx}]"
        (( ++idx ))
    done
    fc_filter+="${fc_pairs}concat=n=${#RECORDED_FILES[@]}:v=1:a=1[outv][outa]"

    if timeout "${MERGE_TIMEOUT_SEC:-1800}" ffmpeg -y "${fc_inputs[@]}" -filter_complex "$fc_filter" \
        -map "[outv]" -map "[outa]" \
        -c:v libx264 -crf "${REENCODE_CRF:-18}" -preset "${REENCODE_PRESET:-veryfast}" \
        -c:a aac -b:a "${REENCODE_AUDIO_BITRATE:-192k}" \
        -movflags +faststart \
        "$output_file" 2>/dev/null; then
        if _merge_covers_segments "$output_file"; then
            log_ok "Segments merged successfully (normalized filter_complex), duration verified"
            for segment in "${RECORDED_FILES[@]}"; do
                rm -f "$segment"
            done
            rm -f "$concat_file"
            return 0
        fi
        log_warn "Merge (normalized filter_complex) produced a short/unverifiable output; trying next merge, segments preserved (H4)"
    fi
    
    log_warn "Merge failed, using largest single segment"
    
    # Fallback: use the largest segment
    local largest_file=""
    local largest_size=0
    for segment in "${RECORDED_FILES[@]}"; do
        local size
        size=$(get_file_size "$segment")
        if (( size > largest_size )); then
            largest_size=$size
            largest_file="$segment"
        fi
    done
    
    if [[ -n "$largest_file" ]]; then
        cp -f "$largest_file" "$output_file"
        # H4: other segments preserved for salvage/artifact, never deleted.
        log_ok "Using largest segment: $(format_size "$largest_size") (all segments preserved, H4)"
        return 0
    fi
    
    rm -f "$concat_file"
    return 1
}

# ═══════════════════════════════════════════════════════════════════════════════
#  MAIN RECORDING ORCHESTRATOR
#  C5: loops segments until stream confirmed ended or budget spent
# ═══════════════════════════════════════════════════════════════════════════════

record_stream() {
    log_header "BULLETPROOF RECORDING ENGINE"
    
    local video_url="${STREAM_URL:-}"
    local video_id="${STREAM_VIDEO_ID:-}"
    local stream_title="${STREAM_TITLE:-Live Stream}"
    
    if [[ -z "$video_url" ]]; then
        log_error "No stream URL provided (STREAM_URL not set)"
        return 1
    fi
    
    log_info "Stream    : ${stream_title}"
    log_info "Video ID  : ${video_id}"
    log_info "URL       : ${video_url}"
    # 10 yt-dlp/streamlink/ytarchive/ffmpeg methods + Method K (browser) unless
    # the operator disabled it. Kept as a computation so this line can never
    # drift from the cascade table again.
    local method_count=11
    [[ "$(browser_assist_mode)" == "off" ]] && method_count=10
    # C4/C5 wall-clock budget: one deadline for the whole recording; every
    # method gets only what remains of it (never a fresh full budget).
    local record_budget="${MAX_RECORD_DURATION:-18000}"
    [[ "$record_budget" =~ ^[0-9]+$ ]] && (( record_budget > 0 )) || record_budget=18000
    RECORD_DEADLINE_EPOCH=$(( $(date +%s) + record_budget ))
    export RECORD_DEADLINE_EPOCH
    log_info "Budget    : ${record_budget}s wall-clock, up to ${MAX_RECORD_SEGMENTS:-50} segments × ${method_count} methods, loop until ended/budget"
    log_info "Browser   : $(browser_assist_mode) ($(browser_session_why_unavailable))"
    log_info "Started   : $(now_pkt)"

    # ── Parallel REAL VOD capture (live-from-start) ─────────────────────────
    # The streamer privates within seconds of ending, so grabbing the VOD
    # after the stream loses the race (2026-12-26: grab at stream end was
    # already private). Capture YouTube's own VOD in the background from
    # recording start, while it is still live/public, in parallel with the
    # main recording and chat. Real VOD only — never a recording copy.
    # Launched once per video_id; post-stream grab stays as second chance.
    local vod_backup_path="${RECORD_DIR}/vod_only_backup.mp4"
    local vod_method_file="${RECORD_DIR}/method_logs/vod_grab_method.txt"
    local vod_grab_log="${RECORD_DIR}/method_logs/vod_grab.log"
    local vod_live_pid=""
    local vod_grab_pid=""
    if [[ -f "${SCRIPT_DIR}/vod-mega-backup.sh" && "${CUSTOM_DURATION_MODE:-false}" != "true" ]]; then
        # shellcheck source=scripts/vod-mega-backup.sh
        source "${SCRIPT_DIR}/vod-mega-backup.sh"
        mkdir -p "${RECORD_DIR}/method_logs"
        rm -f "$vod_backup_path" "$vod_method_file"
        log_info "Launching parallel real-VOD capture (live-from-start) in background..."
        (
            if grab_vod_live_from_start "$video_url" "$vod_backup_path" >"$vod_grab_log" 2>&1; then
                printf '%s' "${VOD_GRAB_METHOD:-yt-dlp}" > "$vod_method_file"
            fi
        ) &
        vod_live_pid=$!
        log_info "Parallel VOD capture started (PID: $vod_live_pid)"
    fi


    # v4: pre-flight liveness check, race-condition guard for streams that
    # end between detection and recording (this lost HbS5TF1atFU).
    log_step "Pre-flight: verifying stream is still live..."
    if is_stream_still_live "$video_id"; then
        log_ok "Pre-flight: stream is LIVE, proceeding"
    else
        log_warn "Pre-flight: stream is NOT live anymore, falling through to VOD rescue"
    fi
    
    # ── Prepare directories ──────────────────────────────────────────────────
    mkdir -p "$RECORD_DIR" "$SEGMENTS_DIR"
    
    # ── Generate output filename ─────────────────────────────────────────────
    local safe_title
    safe_title=$(generate_output_filename "$stream_title")
    local raw_output="${RECORD_DIR}/${safe_title}_raw.mp4"

    set_env "RECORD_OUTPUT_TITLE" "$safe_title"
    set_env "RECORD_RAW_FILE" "$raw_output"
    
    # ── Live Chat Extractor (v5) ─────────────────────────────────────────────
    # Contract: RECORD_CHAT_FILE is the COMPACT replay the dashboard serves
    # ({messages:[{t,a,m}]}), never a raw tool dump.
    #
    # What went wrong before (2026-10-30): chat_downloader was started with
    # `--output chat.json`, which writes a JSON *array*, and that file was
    # handed to Discord/archive as-is. Nothing converted it to the compact
    # format `data/chat/<id>.json` uses, so a successful capture still showed
    # as "Live Chat: Not archived" and never appeared in the dashboard replay.
    # Capture also depended on ONE tool: if chat_downloader was missing or
    # bot-walled, the chat was simply lost. Now:
    #   1. chat_downloader runs live in the background (any CLI/module name),
    #   2. yt-dlp's live_chat replay is the fallback,
    #   3. both are converted, counted, and only N>0 messages count as success,
    #   4. a short bounded retry covers the replay-build lag after a stream ends.
    local chat_raw="${RECORD_DIR}/chat.raw.json"
    local chat_jsonl="${RECORD_DIR}/chat.raw.jsonl"
    local chat_output="${RECORD_DIR}/chat.json"
    local chat_err="${RECORD_DIR}/method_logs/chat.err"
    local chat_replay_err="${RECORD_DIR}/method_logs/chat_replay.err"
    local chat_pid=""
    local chat_bin=""

    _resolve_chat_downloader() {
        command -v chat_downloader &>/dev/null && { echo "chat_downloader"; return 0; }
        command -v chat-downloader  &>/dev/null && { echo "chat-downloader"; return 0; }
        python3 -c "import chat_downloader" &>/dev/null && { echo "__module__"; return 0; }
        return 1
    }

    # Raw dumps (either tool's format or Innertube JSONL) → compact replay;
    # echoes message count. BOTH live sources are converted and merged
    # (multiplicity-preserving union): the first non-empty source used to
    # win outright, so a partial live capture discarded the fuller other
    # source and blocked the replay fallback (H9). Replay fetch/retries
    # live in ONE place: scripts/archive-chat.sh, called with --output below.
    _chat_normalize() {
        : > "$chat_output"
        if ! command -v node >/dev/null 2>&1 || [[ ! -f "${SCRIPT_DIR}/convert-chat.mjs" ]]; then
            echo 0
            return 0
        fi
        local src conv parts=()
        for src in "$chat_jsonl" "$chat_raw"; do
            [[ -s "$src" ]] || continue
            conv="${src}.compact.json"
            node "${SCRIPT_DIR}/convert-chat.mjs" "$src" "$conv" >>"$chat_err" 2>&1 || continue
            [[ -s "$conv" ]] && parts+=("$conv")
        done
        (( ${#parts[@]} > 0 )) || { echo 0; return 0; }
        python3 "${SCRIPT_DIR}/chat/chat_quality.py" merge "$chat_output" "${parts[@]}" \
            >>"$chat_err" 2>&1 || { echo 0; return 0; }
        jq -r '(.messages // []) | length' "$chat_output" 2>/dev/null || echo 0
    }

    # Capture elapsed time is the completeness expectation: a chat ending
    # well before the capturer stopped is partial, however many messages
    # it holds (H9).
    local chat_spawn_epoch
    chat_spawn_epoch=$(date +%s)
    log_info "Spawning live chat capture in background..."
    : > "$chat_err"
    : > "$chat_replay_err"
    local -a chat_cookie_args=()
    if recording_cookies_allowed; then
        chat_cookie_args=(--cookies "$COOKIES_FILE")
    fi

    chat_bin=$(_resolve_chat_downloader) || true
    if [[ -f "${SCRIPT_DIR}/live_chat_recorder.py" ]] && command -v python3 &>/dev/null; then
        python3 "${SCRIPT_DIR}/live_chat_recorder.py" "$video_url" \
            --output "$chat_jsonl" ${chat_cookie_args[@]+"${chat_cookie_args[@]}"} >/dev/null 2>"$chat_err" &
        chat_pid=$!
        LIVE_CHAT_PID="$chat_pid"
        log_info "Live chat recorder started (innertube, PID: $chat_pid)"
    elif [[ -n "$chat_bin" ]]; then
        if [[ "$chat_bin" == "__module__" ]]; then
            python3 -m chat_downloader "$video_url" --output "$chat_raw" \
                ${chat_cookie_args[@]+"${chat_cookie_args[@]}"} --message_groups all >/dev/null 2>"$chat_err" &
        else
            "$chat_bin" "$video_url" --output "$chat_raw" \
                ${chat_cookie_args[@]+"${chat_cookie_args[@]}"} --message_groups all >/dev/null 2>"$chat_err" &
        fi
        chat_pid=$!
        LIVE_CHAT_PID="$chat_pid"
        log_info "Chat downloader started (${chat_bin}, PID: $chat_pid)"
    else
        log_warn "No live chat capturer available (live_chat_recorder / chat-downloader), will try yt-dlp replay"
    fi
    
    # ── Recording Loop (C5) ─────────────────────────────────────────────────
    # Segments are decoupled from attempts: keep recording segment after
    # segment until the stream is CONFIRMED ended or the wall-clock budget
    # is spent. A generous segment cap bounds pathological flapping, and a
    # consecutive-failure cap triggers a cooldown (not abandonment) while
    # the stream is still live.
    local max_segments="${MAX_RECORD_SEGMENTS:-50}"
    [[ "$max_segments" =~ ^[0-9]+$ ]] && (( max_segments > 0 )) || max_segments=50
    [[ "${CUSTOM_DURATION_MODE:-false}" == "true" ]] && max_segments=1
    local max_consecutive_failures="${MAX_CONSECUTIVE_RECORD_FAILURES:-3}"
    [[ "$max_consecutive_failures" =~ ^[0-9]+$ ]] && (( max_consecutive_failures > 0 )) || max_consecutive_failures=3
    local attempt=1
    local consecutive_failures=0
    local ever_succeeded=false
    rm -f "$(_disk_low_marker)" 2>/dev/null || true

    while (( attempt <= max_segments )); do
        if (( $(_record_remaining_budget) <= 0 )); then
            log_warn "Recording budget spent, stopping segment loop"
            break
        fi
        log_separator

        if attempt_recording "$video_url" "$attempt"; then
            RECORDING_SUCCESS=true
            ever_succeeded=true
            consecutive_failures=0
            log_ok "Segment ${attempt} produced a valid recording"
        else
            (( ++consecutive_failures ))
            log_warn "Segment ${attempt} failed (${consecutive_failures}/${max_consecutive_failures} consecutive failure(s))"
        fi

        if [[ -f "$(_disk_low_marker)" ]]; then
            log_warn "Disk-low stop: finalizing captured segments instead of recording more (H6)"
            break
        fi
        if [[ "${CUSTOM_DURATION_MODE:-false}" == "true" ]]; then
            log_info "Custom duration mode, single-shot recording complete. Breaking loop."
            break
        fi
        if (( attempt >= max_segments )); then
            log_warn "Segment cap ${max_segments} reached, stopping segment loop"
            break
        fi
        if (( $(_record_remaining_budget) <= 0 )); then
            log_warn "Recording budget spent, stopping segment loop"
            break
        fi

        # Still live? Resume immediately (mid-stream drop / short segment).
        log_info "Checking if stream is still live..."
        if is_stream_still_live "$video_id" || _chat_is_actively_growing "$chat_jsonl" "$chat_raw" "${chat_pid:-}"; then
            if (( consecutive_failures >= max_consecutive_failures )); then
                local cooldown="${RECORD_FAILURE_COOLDOWN_SEC:-60}"
                [[ "$cooldown" =~ ^[0-9]+$ ]] || cooldown=60
                local remaining_now
                remaining_now=$(_record_remaining_budget)
                (( cooldown > remaining_now )) && cooldown="$remaining_now"
                log_warn "Stream still LIVE after ${consecutive_failures} consecutive failures; cooling down ${cooldown}s, then retrying live cascade (not VOD rescue)"
                (( cooldown > 0 )) && sleep "$cooldown"
                consecutive_failures=0
            else
                log_info "Stream is still live, recording next segment"
            fi
            (( ++attempt ))
            continue
        fi

        # Not confirmed live. After a successful segment, verify the end
        # over up to 240s before stopping (a transient detection miss must
        # not truncate a live stream). With no segment yet, fall through
        # to VOD rescue promptly — the VOD privates within seconds.
        if [[ "$ever_succeeded" == "true" ]]; then
            log_info "Waiting up to 240s (4 minutes) to verify stream truly ended..."
            local wait_iters=0 is_ended="true"
            while (( wait_iters < 8 )); do
                (( $(_record_remaining_budget) <= 0 )) && break
                sleep 30
                (( ++wait_iters ))
                if is_stream_still_live "$video_id" || _chat_is_actively_growing "$chat_jsonl" "$chat_raw" "${chat_pid:-}"; then
                    log_warn "Stream confirmed still live during cooldown! Resuming recording loop..."
                    is_ended="false"
                    break
                fi
            done
            if [[ "$is_ended" == "true" ]]; then
                log_info "Stream has verified ended, stopping recording loop"
                break
            fi
            (( ++attempt ))
            continue
        fi

        log_info "Stream has ended, stopping recording loop"
        break
    done

    # ── Check Results ────────────────────────────────────────────────────────
    log_separator

    # ── VOD second chance (zero-delay post-stream grab) ─────────────────────
    # The parallel live-from-start capture launched at recording start is
    # the primary real-VOD path. Only if it already finished without a
    # valid VOD do we launch the post-stream grab here, immediately as the
    # recording loop finishes — BEFORE chat shutdown/merge — racing the
    # streamer's Private button with zero extra delay. If the parallel
    # capture is still running (finishing its merge), it is reaped with a
    # bounded wait in the completeness section below.
    if [[ -f "${SCRIPT_DIR}/vod-mega-backup.sh" && "${CUSTOM_DURATION_MODE:-false}" != "true" ]]; then
        if [[ -n "$vod_live_pid" ]] && kill -0 "$vod_live_pid" 2>/dev/null; then
            log_info "Parallel VOD capture still running (PID: $vod_live_pid), will reap after merge"
        elif vod_file_valid "$vod_backup_path"; then
            log_ok "Parallel real-VOD capture already saved the VOD"
        else
            log_info "Parallel VOD capture missed; launching zero-delay post-stream VOD grab..."
            (
                if grab_vod_fast "$video_url" "$vod_backup_path" >>"$vod_grab_log" 2>&1; then
                    printf '%s' "${VOD_GRAB_METHOD:-yt-dlp}" > "$vod_method_file"
                fi
            ) &
            vod_grab_pid=$!
        fi
    fi
    
    # Stop live chat capturer gracefully
    if [[ -n "${chat_pid:-}" ]]; then
        log_info "Stopping live chat capturer..."
        kill -TERM "$chat_pid" 2>/dev/null || kill -9 "$chat_pid" 2>/dev/null || true
        wait "$chat_pid" 2>/dev/null || true
    fi

    if [[ -s "$chat_err" ]]; then
        log_info "Live chat capture log tail: $(tail -3 "$chat_err" 2>/dev/null | tr '\n' ' ' | cut -c1-180)"
    fi

    # ── Chat validation + normalisation + fallbacks ──────────────────────────
    # 1. convert + merge what the background capture wrote (both sources)
    # 2. if that is empty OR partial vs capture elapsed time, run the shared
    #    capture (yt-dlp replay + retries), which merges into the partial
    #    and can never shrink it (H9)
    # 3. publish only a real replay: N>0 messages, never a bare `[]`
    local chat_msgs=0 chat_reason=""
    chat_msgs=$(_chat_normalize)
    local chat_expected=$(( $(date +%s) - chat_spawn_epoch ))
    (( chat_expected < 0 )) && chat_expected=0

    local chat_rc=0
    if (( chat_msgs == 0 )) || ! python3 "${SCRIPT_DIR}/chat/chat_quality.py" stats "$chat_output" \
            --expected-duration "$chat_expected" >/dev/null 2>&1; then
        log_warn "Live chat capture empty/partial (${chat_msgs} messages, expected ~${chat_expected}s span), fetching the replay (yt-dlp + chat-downloader)…"
        bash "${SCRIPT_DIR}/archive-chat.sh" "$video_url" \
            --output "$chat_output" \
            --wait "${CHAT_REPLAY_WAIT:-180}" \
            --expected-duration "$chat_expected" \
            --force >>"$chat_replay_err" 2>&1 || chat_rc=$?
        chat_msgs=0
        if [[ -s "$chat_output" ]]; then
            chat_msgs=$(jq -r '(.messages // []) | length' "$chat_output" 2>/dev/null || echo 0)
        fi
        if (( chat_rc == 5 )); then
            log_warn "Chat replay still partial after merge (${chat_msgs} messages); chat-archiver will recapture"
        fi
    fi

    if (( chat_msgs > 0 )); then
        log_ok "Chat log captured: ${chat_msgs} messages"
        set_env "RECORD_CHAT_FILE"     "$chat_output"
        set_env "RECORD_CHAT_MESSAGES" "$chat_msgs"
        set_env "RECORD_CHAT_REASON"   "captured ${chat_msgs} messages"
    else
        if [[ ! -f "${SCRIPT_DIR}/live_chat_recorder.py" ]] && [[ -z "$chat_bin" ]] && ! command -v yt-dlp >/dev/null 2>&1; then
            chat_reason="no chat tool available (live_chat_recorder / chat-downloader / yt-dlp)"
        elif (( chat_rc == 4 )); then
            chat_reason="video turned private on YouTube after stream ended"
        else
            local err_src="$chat_replay_err"
            [[ ! -s "$err_src" ]] && err_src="$chat_err"
            chat_reason="no chat replay yet ($(tail -1 "$err_src" 2>/dev/null | tr -d '\n' | cut -c1-70))"
        fi
        log_warn "No chat log captured, ${chat_reason}"
        set_env "RECORD_CHAT_REASON" "$chat_reason"
    fi

    # If every live method failed but the parallel real-VOD capture
    # succeeded, the real VOD itself becomes the recording — no need to
    # race the Private button again in the rescue below.
    if [[ ${#RECORDED_FILES[@]} -eq 0 && -f "${SCRIPT_DIR}/vod-mega-backup.sh" && "${CUSTOM_DURATION_MODE:-false}" != "true" ]]; then
        vod_file_valid "$vod_backup_path" || salvage_vod_tracks "$vod_backup_path" || true
        if vod_file_valid "$vod_backup_path"; then
            local vod_segment="${RECORD_DIR}/vod_live_from_start.mp4"
            cp -f "$vod_backup_path" "$vod_segment"
            RECORDED_FILES+=("$vod_segment")
            [[ -s "$vod_method_file" ]] && VOD_GRAB_METHOD="$(cat "$vod_method_file" 2>/dev/null || true)"
            _note_recording_method "Real VOD (parallel live-from-start): ${VOD_GRAB_METHOD:-yt-dlp}" "yt-dlp (live VOD)" "auto"
            log_ok "Live methods failed, but parallel real-VOD capture saved the stream"
        fi
    fi

    if [[ ${#RECORDED_FILES[@]} -eq 0 ]]; then
        log_warn "═══ LIVE RECORDING FAILED, TRYING VOD RESCUE ═══"
        log_info "All live methods failed, attempting to grab VOD replay before it goes private..."
        
        # ── VOD RESCUE FALLBACK ──────────────────────────────────────────
        # After a stream ends, the VOD stays public for a few minutes
        # before the streamer can make it private. We try anonymous
        # download methods to grab it in that window.
        # This works even with EXPIRED cookies.
        # ─────────────────────────────────────────────────────────────────
        
        local vod_rescued=false
        local vod_rescue_aborted_live=false
        local vod_output_base="${RECORD_DIR}/vod_rescue"
        # C5: VOD rescue is ended-only and bounded by ONE total deadline
        # (wait + every client), never per-client timeouts stacking.
        local vod_rescue_timeout="${VOD_RESCUE_TIMEOUT_SEC:-1800}"
        [[ "$vod_rescue_timeout" =~ ^[0-9]+$ ]] && (( vod_rescue_timeout > 0 )) || vod_rescue_timeout=1800
        local vod_rescue_deadline=$(( $(date +%s) + vod_rescue_timeout ))

        # v4: VOD rescue now waits up to 30 min for the VOD to appear AND
        # tries 6 methods instead of 3. Some streamers private the VOD within
        # seconds of ending; we poll every 60s for up to 30 min, then try
        # each method.
        log_info "Waiting for VOD to become available (total rescue budget ${vod_rescue_timeout}s)..."
        local vod_wait_iters=0
        local max_vod_wait=30  # 30 iterations × 60s = 30 min
        local vod_url="https://www.youtube.com/watch?v=${video_id}"
        while (( vod_wait_iters < max_vod_wait )); do
            if is_stream_still_live "$video_id"; then
                log_warn "VOD rescue: stream is STILL live, aborting rescue (live cascade owns a live stream, not VOD clients)"
                vod_rescue_aborted_live=true
                break
            fi
            if (( $(date +%s) >= vod_rescue_deadline )); then
                log_warn "VOD rescue: total budget ${vod_rescue_timeout}s spent waiting"
                break
            fi
            local http_code
            http_code=$(curl -s -o /dev/null -w '%{http_code}' \
                --max-time 15 -L "$vod_url" 2>/dev/null || echo "000")
            if [[ "$http_code" == "200" ]]; then
                log_ok "VOD is now accessible (after $((vod_wait_iters * 60))s)"
                break
            fi
            log_info "VOD not yet available (HTTP $http_code), waiting 60s more... [$((vod_wait_iters + 1))/${max_vod_wait}]"
            local vod_sleep=60 vod_left=$(( vod_rescue_deadline - $(date +%s) ))
            (( vod_left < vod_sleep )) && vod_sleep="$vod_left"
            (( vod_sleep > 0 )) && sleep "$vod_sleep"
            (( ++vod_wait_iters ))
        done

        # VOD clients are DATA: "client-id|display-label" travel together so
        # the label can never drift from the client it names (same class of
        # bug as the main cascade's old parallel arrays).
        local vod_methods=(
            "android_vr|Android VR (anonymous)"
            "ios|iOS (anonymous)"
            "mweb|Mobile Web (anonymous)"
            "web|Web (default client)"
            "tv_samsung|TV Samsung (new default, anonymous)"
            "visionos|visionOS (new default, anonymous)"
            "tv_downgraded|TV Downgraded (new logged-in default)"
            "tv_embedded|TV Embedded (cookie-friendly)"
            "web_creator|Web Creator (alt client)"
        )

        local vod_idx=0
        for row in "${vod_methods[@]}"; do
            [[ "$vod_rescue_aborted_live" == "true" ]] && break
            if is_stream_still_live "$video_id"; then
                log_warn "VOD rescue: stream is STILL live, aborting rescue before client attempts"
                vod_rescue_aborted_live=true
                break
            fi
            local vod_remaining=$(( vod_rescue_deadline - $(date +%s) ))
            if (( vod_remaining <= 0 )); then
                log_warn "VOD rescue: total budget ${vod_rescue_timeout}s spent, skipping remaining clients"
                break
            fi
            local client="${row%%|*}"
            local mname="${row#*|}"
            vod_idx=$((vod_idx + 1))
            # H4: per-client filename; a later client must not overwrite
            # an earlier client's partial VOD rescue capture.
            local vod_output="${vod_output_base}_${client}.mp4"

            log_info "  VOD Rescue attempt ${vod_idx}/${#vod_methods[@]}: ${mname}..."
            
            # Try downloading the full VOD (not live, just the replay)
            if timeout "$vod_remaining" yt-dlp \
                --socket-timeout "${YTDLP_SOCKET_TIMEOUT:-30}" --retries "${YTDLP_RETRIES:-10}" --fragment-retries "${YTDLP_FRAGMENT_RETRIES:-10}" \
                --extractor-args "youtube:player_client=${client}" \
                --no-part \
                --no-continue \
                --no-check-certificates \
                --no-live-from-start \
                -f "bestvideo[height<=1080][ext=mp4]+bestaudio[ext=m4a]/bestvideo[height<=1080]+bestaudio/best[height<=1080]/best" \
                --merge-output-format mp4 \
                -o "$vod_output" \
                "$video_url" 2>&1 | tail -5; then
                
                # Check if file is valid
                if [[ -f "$vod_output" ]]; then
                    local vod_size
                    vod_size=$(get_file_size "$vod_output")
                    if (( vod_size >= 5000000 )); then  # At least 5MB
                        log_ok "  VOD Rescue SUCCESS! Method: ${mname}, $(format_size "$vod_size")"
                        RECORDED_FILES+=("$vod_output")
                        RECORDING_SUCCESS=true
                        vod_rescued=true
                        _note_recording_method "VOD rescue: ${mname}" "yt-dlp (post-stream VOD)" "cookieless"
                        break
                    else
                        log_warn "  VOD file too small ($(format_size "$vod_size")), preserved, trying next method (H4)"
                    fi
                fi
            fi
            
            # Also try with cookies if available (they might still work for VOD even if live failed)
            # Skipped entirely under PUBLIC_STREAM_ONLY=true (permanent cookieless mode)
            vod_remaining=$(( vod_rescue_deadline - $(date +%s) ))
            if [[ "$vod_rescued" != "true" ]] && (( vod_remaining > 0 )) && recording_cookies_allowed; then
                log_info "  VOD Rescue retry with cookies: ${mname}..."
                if timeout "$vod_remaining" yt-dlp \
                    --socket-timeout "${YTDLP_SOCKET_TIMEOUT:-30}" --retries "${YTDLP_RETRIES:-10}" --fragment-retries "${YTDLP_FRAGMENT_RETRIES:-10}" \
                    --cookies "$COOKIES_FILE" \
                    --extractor-args "youtube:player_client=${client}" \
                    --no-part \
                    --no-continue \
                    --no-check-certificates \
                    --no-live-from-start \
                    -f "bestvideo[height<=1080][ext=mp4]+bestaudio[ext=m4a]/bestvideo[height<=1080]+bestaudio/best[height<=1080]/best" \
                    --merge-output-format mp4 \
                    -o "$vod_output" \
                    "$video_url" 2>&1 | tail -5; then
                    
                    if [[ -f "$vod_output" ]]; then
                        local vod_size
                        vod_size=$(get_file_size "$vod_output")
                        if (( vod_size >= 5000000 )); then
                            log_ok "  VOD Rescue SUCCESS (with cookies)! Method: ${mname}, $(format_size "$vod_size")"
                            RECORDED_FILES+=("$vod_output")
                            RECORDING_SUCCESS=true
                            vod_rescued=true
                            _note_recording_method "VOD rescue (cookies): ${mname}" "yt-dlp (post-stream VOD)" "cookies"
                            break
                        else
                            log_warn "  VOD (cookies) file too small, preserved (H4): $vod_output"
                        fi
                    fi
                fi
            fi
            
            sleep 5
        done
        
        if [[ "$vod_rescued" != "true" ]]; then
            log_error "═══ RECORDING FAILED ═══"
            log_error "All live methods AND VOD rescue failed"

            # v4: dump a diagnostic summary so the Discord alert has real data
            log_separator
            log_error "DIAGNOSTIC SUMMARY"
            log_info "  Stream URL : ${video_url}"
            log_info "  Video ID : ${video_id}"
            log_info "  WARP : ${WARP_CONNECTED:-unknown} (IP: ${WARP_IP:-${ORIGINAL_IP:-unknown}})"
            log_info "  PoToken : $(curl -fsS --max-time 1 http://127.0.0.1:4416/ping >/dev/null 2>&1 && echo running || echo NOT_RUNNING)"
            log_info "  Cookies : ${COOKIE_STATUS:-unknown} ($(if [[ -f "${COOKIES_FILE:-cookies.txt}" ]]; then wc -l < "${COOKIES_FILE:-cookies.txt}"; else echo 0; fi) lines, ${COOKIES_FILE:-cookies.txt})"
            log_info "  Method failures captured : $(wc -l < "$METHOD_FAILURE_LOG" 2>/dev/null || echo 0) lines"
            log_separator
            log_info "Last 20 lines of failure log:"
            tail -20 "$METHOD_FAILURE_LOG" 2>/dev/null || echo "  (no failure log captured)"
            log_separator

            set_env "RECORDING_SUCCESS" "false"
            set_env "METHOD_FAILURE_LOG" "$METHOD_FAILURE_LOG"
            set_output "recording_success" "false"
            log_error "The stream may have been made private before we could grab it"
            log_error "Check the Discord notification for the diagnostic dump above."
            return 1
        fi
    fi
    
    log_ok "═══ RECORDED ${#RECORDED_FILES[@]} SEGMENT(S) ═══"
    for f in "${RECORDED_FILES[@]}"; do
        log_info "  → $(basename "$f") ($(format_size "$(get_file_size "$f")"))"
    done
    
    # ── Merge segments ───────────────────────────────────────────────────────
    if merge_segments "$raw_output"; then
        log_ok "Final raw file: $(basename "$raw_output") ($(format_size "$(get_file_size "$raw_output")"))"
    else
        log_error "Failed to produce final output file"
        set_env "RECORDING_SUCCESS" "false"
        set_output "recording_success" "false"
        return 1
    fi

    # ── Chat-span completeness check + parallel VOD backup/rescue result ────
    # Trust live chat span as the ground-truth duration standard. Reap the
    # parallel live-from-start VOD capture (bounded wait, then salvage its
    # tracks if the merge died at privating); the post-stream grab is the
    # second chance if the parallel capture missed.
    if [[ -f "${SCRIPT_DIR}/vod-mega-backup.sh" && "${CUSTOM_DURATION_MODE:-false}" != "true" ]]; then
        if [[ -n "$vod_live_pid" ]] && kill -0 "$vod_live_pid" 2>/dev/null; then
            log_info "Waiting for parallel VOD capture to finish (PID: ${vod_live_pid}, max ${VOD_LIVE_WAIT_SEC:-900}s)..."
            local vod_waited=0
            while kill -0 "$vod_live_pid" 2>/dev/null && (( vod_waited < ${VOD_LIVE_WAIT_SEC:-900} )); do
                sleep 5
                vod_waited=$((vod_waited + 5))
            done
            if kill -0 "$vod_live_pid" 2>/dev/null; then
                log_warn "Parallel VOD capture still running after ${vod_waited}s; stopping it and salvaging tracks"
                kill -TERM "$vod_live_pid" 2>/dev/null || true
                sleep 10
                kill -9 "$vod_live_pid" 2>/dev/null || true
            fi
            wait "$vod_live_pid" 2>/dev/null || true
        fi
        if [[ -n "$vod_grab_pid" ]]; then
            log_info "Waiting for post-stream VOD grab (PID: ${vod_grab_pid})..."
            wait "$vod_grab_pid" 2>/dev/null || true
        fi
        [[ -s "$vod_method_file" ]] && VOD_GRAB_METHOD="$(cat "$vod_method_file" 2>/dev/null || true)"
        [[ -s "$vod_grab_log" ]] && tail -5 "$vod_grab_log" 2>/dev/null || true

        # Merge may have died when the stream went private: salvage tracks.
        vod_file_valid "$vod_backup_path" || salvage_vod_tracks "$vod_backup_path" || true

        check_partial_against_chat "$raw_output" "$chat_output" "$chat_jsonl" || true

        if ! vod_file_valid "$vod_backup_path" && [[ -z "$vod_grab_pid" ]]; then
            # Second chance: post-stream grab (also covers the partial
            # retry). Real VOD only, never a recording copy. Skipped when
            # the zero-delay grab already ran at recording-loop end.
            log_info "No valid real VOD yet; trying post-stream VOD grab as second chance..."
            if grab_vod_fast "$video_url" "$vod_backup_path"; then
                printf '%s' "${VOD_GRAB_METHOD:-yt-dlp}" > "$vod_method_file"
            fi
            vod_file_valid "$vod_backup_path" || salvage_vod_tracks "$vod_backup_path" || true
        fi

        # ── Main-source decision (2026-12-27, Muneeb) ─────────────────────
        # Complete real VOD is MAIN: every service upload, Discord link and
        # index link carries the VOD; the stream recording is preserved
        # separately and uploaded ONLY to MEGA as backup. STRICT gate: an
        # incomplete/shorter VOD never promotes, no exceptions — then the
        # recording stays MAIN on all services (previous behaviour).
        MAIN_SOURCE="recording"
        VOD_IS_MAIN="false"
        RECORDING_BACKUP_FILE=""
        VOD_COMPLETENESS="invalid"
        if vod_file_valid "$vod_backup_path"; then
            log_ok "Real VOD saved for MEGA collection: $(format_size "$(get_file_size "$vod_backup_path")") via ${VOD_GRAB_METHOD:-yt-dlp}"
            set_env "VOD_BACKUP_FILE" "$vod_backup_path"
            VOD_COMPLETENESS="$(vod_completeness "$vod_backup_path" "${RECORD_CHAT_SPAN_SEC:-0}")"
            local vod_len live_len
            vod_len=$(_video_duration_sec "$vod_backup_path")
            live_len="${RECORD_VIDEO_DUR_SEC:-0}"
            if [[ "$VOD_COMPLETENESS" == "ok" ]] && (( live_len == 0 || vod_len + ${PARTIAL_TOLERANCE_SEC:-120} >= live_len )); then
                # Preserve the recording FIRST, verified by size, before the
                # main file is touched. If preservation fails, do not promote.
                local rec_backup="${RECORD_DIR}/$(basename "${raw_output%_raw.mp4}")_recording_backup.mp4"
                local preserved="false"
                if [[ "${RECORD_METHOD_DESC:-}" == *"VOD rescue"* ]]; then
                    # Main file already IS a VOD rescue; no separate recording.
                    preserved="true"
                    rec_backup=""
                    log_info "Main file already a VOD rescue; no separate recording backup"
                elif [[ "$(sha256sum "$raw_output" 2>/dev/null | cut -d' ' -f1)" == "$(sha256sum "$vod_backup_path" 2>/dev/null | cut -d' ' -f1)" ]]; then
                    # Identical hash: one copy serves both, never upload twice.
                    preserved="true"
                    rec_backup=""
                    set_env "RECORDING_BACKUP_IDENTICAL" "true"
                    log_info "Recording and VOD identical (hash match); single copy is main + backup"
                elif cp -f "$raw_output" "${rec_backup}.tmp" \
                    && [[ "$(get_file_size "${rec_backup}.tmp")" == "$(get_file_size "$raw_output")" ]] \
                    && mv -f "${rec_backup}.tmp" "$rec_backup"; then
                    preserved="true"
                    log_ok "Recording preserved separately for MEGA-only backup: $(basename "$rec_backup")"
                else
                    rm -f "${rec_backup}.tmp"
                    log_warn "Could not preserve recording copy; NOT promoting VOD, recording stays main"
                fi
                if [[ "$preserved" == "true" ]]; then
                    # Atomic-ish swap: copy VOD beside main, verify, then move.
                    if cp -f "$vod_backup_path" "${raw_output}.vodtmp" \
                        && [[ "$(get_file_size "${raw_output}.vodtmp")" == "$(get_file_size "$vod_backup_path")" ]] \
                        && mv -f "${raw_output}.vodtmp" "$raw_output"; then
                        MAIN_SOURCE="vod"
                        VOD_IS_MAIN="true"
                        RECORDING_BACKUP_FILE="$rec_backup"
                        log_ok "Complete real VOD (${vod_len}s, completeness ok) promoted to MAIN; recording backup is MEGA-only"
                        _note_recording_method "Real VOD (main): ${VOD_GRAB_METHOD:-yt-dlp}" "yt-dlp (live-from-start VOD)" "auto"
                        check_partial_against_chat "$raw_output" "$chat_output" "$chat_jsonl" || true
                    else
                        rm -f "${raw_output}.vodtmp"
                        log_warn "VOD promotion copy failed; recording stays main"
                    fi
                fi
            else
                log_warn "VOD not promoted to main (completeness=${VOD_COMPLETENESS}, vod=${vod_len}s, recording=${live_len}s); recording stays MAIN on all services"
            fi
        else
            log_warn "No valid real VOD; recording stays MAIN on all services"
        fi
        set_env "MAIN_SOURCE" "$MAIN_SOURCE"
        set_env "VOD_IS_MAIN" "$VOD_IS_MAIN"
        set_env "RECORDING_BACKUP_FILE" "$RECORDING_BACKUP_FILE"
        set_env "VOD_COMPLETENESS" "$VOD_COMPLETENESS"

        set_env "RECORD_IS_PARTIAL"     "${RECORD_IS_PARTIAL:-false}"
        set_env "RECORD_PARTIAL_REASON" "${RECORD_PARTIAL_REASON:-}"
        set_env "RECORD_CHAT_SPAN_SEC"  "${RECORD_CHAT_SPAN_SEC:-0}"
        set_env "RECORD_CHAT_SPAN_FMT"  "${RECORD_CHAT_SPAN_FMT:-}"
    fi
    
    # ── Record end time ──────────────────────────────────────────────────────
    # Telemetry: the notification must be able to answer "how was this
    # captured?" (CDP browser vs cookies vs a cookieless yt-dlp client).
    if [[ -n "$RECORD_METHOD_DESC" ]]; then
        log_ok "Recorded via: ${RECORD_METHOD_DESC} → ${RECORD_METHOD_TOOL} (${RECORD_METHOD_AUTH})"
    else
        log_warn "Recording method telemetry missing, reporting 'unknown'"
        _note_recording_method "unknown" "unknown" "unknown"
    fi

    set_env "STREAM_END_EPOCH" "$(now_epoch)"
    set_env "STREAM_END_TIME" "$(now_pkt)"
    set_env "RECORDING_SUCCESS" "true"
    set_env "RECORDING_RAW_FILE" "$raw_output"
    set_output "recording_success" "true"
    set_output "raw_file" "$raw_output"
    
    log_ok "Recording completed at: $(now_pkt)"
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════════
#  ENTRY POINT
# ═══════════════════════════════════════════════════════════════════════════════

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    record_stream
fi
