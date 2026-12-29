#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  STREAM RECORDER, TRIPLE-LAYER LIVE STREAM DETECTION                         ║
# ║  Uses 5 independent methods to detect if a YouTube channel is live.          ║
# ║  If ANY method detects a live stream → proceed to recording.                 ║
# ║  If ALL methods find nothing → exit silently.                                ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/utils.sh"

# Real-browser detection (Method 5) + cookie minting live here. Sourced
# defensively: detection must still work if the helper is missing.
if [[ -f "$SCRIPT_DIR/browser-session.sh" ]]; then
    # shellcheck disable=SC1091
    source "$SCRIPT_DIR/browser-session.sh"
fi

# ═══════════════════════════════════════════════════════════════════════════════
#  GLOBAL VARIABLES, set by detection methods
# ═══════════════════════════════════════════════════════════════════════════════

DETECTED_VIDEO_ID=""
DETECTED_TITLE=""
DETECTED_CHANNEL=""
DETECTED_THUMBNAIL=""
DETECTED_METHOD=""
DETECTED_URL=""

# Set to "true" whenever a method sees YouTube's bot interstitial instead of
# content. Method 5 (real browser) only runs when this flag is up, so a normal
# "channel is not live" poll stays fast and never pays for a Chrome launch.
DETECT_BOT_WALL="${DETECT_BOT_WALL:-false}"

# _is_botwall_text <text> → 0 when the text is YouTube's bot/consent wall
_is_botwall_text() {
    local text="${1:-}"
    [[ -n "$text" ]] || return 1
    grep -qiE "confirm you('| a)re not a bot|unusual traffic|this request looks automated|sign in to confirm" <<< "$text"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  URL SANITIZER
#  Handles whether the user entered a raw handle or a full YouTube URL
# ═══════════════════════════════════════════════════════════════════════════════

get_live_url() {
    local channel_input
    channel_input=$(echo "${YOUTUBE_CHANNEL_ID:-$DEFAULT_CHANNEL_HANDLE}" | tr -d '[:space:]')
    local channel_handle
    
    if [[ "$channel_input" =~ youtube\.com/([^/\?]+) ]]; then
        channel_handle="${BASH_REMATCH[1]}"
    else
        channel_handle="$channel_input"
    fi
    
    # Handle raw UC channel IDs → use channel/ prefix
    if [[ "$channel_handle" =~ ^UC[a-zA-Z0-9_-]{20,}$ ]]; then
        channel_handle="channel/${channel_handle}"
    elif [[ "$channel_handle" != "@"* ]] && [[ "$channel_handle" != "channel/"* ]] && [[ "$channel_handle" != "c/"* ]]; then
        channel_handle="@${channel_handle}"
    fi
    
    echo "https://www.youtube.com/${channel_handle}/live"
}

get_streams_url() {
    local channel_input
    channel_input=$(echo "${YOUTUBE_CHANNEL_ID:-$DEFAULT_CHANNEL_HANDLE}" | tr -d '[:space:]')
    local channel_handle
    
    if [[ "$channel_input" =~ youtube\.com/([^/\?]+) ]]; then
        channel_handle="${BASH_REMATCH[1]}"
    else
        channel_handle="$channel_input"
    fi
    
    # Handle raw UC channel IDs → use channel/ prefix
    if [[ "$channel_handle" =~ ^UC[a-zA-Z0-9_-]{20,}$ ]]; then
        channel_handle="channel/${channel_handle}"
    elif [[ "$channel_handle" != "@"* ]] && [[ "$channel_handle" != "channel/"* ]] && [[ "$channel_handle" != "c/"* ]]; then
        channel_handle="@${channel_handle}"
    fi
    
    echo "https://www.youtube.com/${channel_handle}/streams"
}

get_videos_url() {
    local live_url
    live_url=$(get_live_url)
    echo "${live_url%/live}/videos"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  FORCE RECORD, latest channel video when not live (manual testing)
# ═══════════════════════════════════════════════════════════════════════════════

detect_force_record() {
    log_warn "FORCE_RECORD enabled, targeting latest channel video"
    local videos_url
    videos_url=$(get_videos_url)
    local -a cookies_args=()
    [[ -f "${COOKIES_FILE:-cookies.txt}" ]] && cookies_args=(--cookies "${COOKIES_FILE:-cookies.txt}")

    DETECTED_VIDEO_ID=$(yt-dlp "${cookies_args[@]}" --flat-playlist --playlist-end 1 \
        --print "%(id)s" "$videos_url" 2>/dev/null | head -1) || true

    if [[ -z "$DETECTED_VIDEO_ID" ]]; then
        log_error "FORCE_RECORD: could not resolve a video from ${videos_url}"
        return 1
    fi

    DETECTED_URL="https://www.youtube.com/watch?v=${DETECTED_VIDEO_ID}"
    DETECTED_TITLE=$(yt-dlp "${cookies_args[@]}" --print "%(title)s" "$DETECTED_URL" 2>/dev/null | head -1) || DETECTED_TITLE="Forced Recording"
    DETECTED_CHANNEL="${CHANNEL_DISPLAY_NAME:-${RECORDER_NAME:-The Muslim Lantern}}"
    DETECTED_THUMBNAIL="https://i.ytimg.com/vi/${DETECTED_VIDEO_ID}/maxresdefault.jpg"
    DETECTED_METHOD="force_record"
    log_ok "FORCE_RECORD target: ${DETECTED_VIDEO_ID}, ${DETECTED_TITLE}"
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════════
#  METHOD 1: /live Redirect Check (Fastest, 1-2 seconds)
#  Checks if youtube.com/@channel/live redirects to a video page
# ═══════════════════════════════════════════════════════════════════════════════

detect_method_1_redirect() {
    log_step "Method 1: Checking /live redirect..."
    
    local live_url
    live_url=$(get_live_url)
    local user_agent
    user_agent=$(rotate_user_agent)
    
    # Follow redirects and capture the final URL
    local bypass_cookie="CONSENT=YES+cb.20230101-00-p0.en+FX+414; SOCS=CAI"
    local cookie_args=(-H "Cookie: ${bypass_cookie}")
    # Also use YouTube auth cookies if available
    if [[ -f "cookies.txt" ]] && [[ -s "cookies.txt" ]]; then
        cookie_args=(-b "cookies.txt")
    fi
    
    local final_url
    final_url=$(curl -sL -o /dev/null -w '%{url_effective}' \
        --max-time 15 \
        -H "User-Agent: ${user_agent}" \
        "${cookie_args[@]}" \
        -H "Accept-Language: en-US,en;q=0.9" \
        -H "Accept: text/html,application/xhtml+xml" \
        "$live_url" 2>/dev/null) || {
        log_warn "Method 1: curl failed"
        return 1
    }
    
    log_debug "Method 1: Final URL = ${final_url}"
    
    # Check if it redirected to a video (contains /watch?v= or video ID in URL)
    local video_id=""
    if [[ "$final_url" =~ watch\?v=([a-zA-Z0-9_-]{11}) ]]; then
        video_id="${BASH_REMATCH[1]}"
    elif [[ "$final_url" =~ /live/([a-zA-Z0-9_-]{11}) ]]; then
        video_id="${BASH_REMATCH[1]}"
    elif [[ "$final_url" =~ youtu\.be/([a-zA-Z0-9_-]{11}) ]]; then
        video_id="${BASH_REMATCH[1]}"
    fi
    
    if [[ -z "$video_id" ]]; then
        log_info "Method 1: No live stream detected (no redirect to video)"
        return 1
    fi
    
    log_info "Method 1: Found video ID = ${video_id}"
    
    # Verify it's actually live by fetching the page
    random_sleep 1 3
    local page_content
    page_content=$(curl -s --max-time 15 \
        -H "User-Agent: ${user_agent}" \
        -H "Accept-Language: en-US,en;q=0.9" \
        "https://www.youtube.com/watch?v=${video_id}" 2>/dev/null) || {
        log_warn "Method 1: Failed to fetch video page"
        return 1
    }
    
    if _is_botwall_text "$page_content"; then
        DETECT_BOT_WALL="true"
        log_warn "Method 1: bot wall detected on the watch page"
    fi

    # Check for live indicators (strictly isLiveNow to avoid VOD false positives)
    if ! grep -qE '"isLiveNow"\s*:\s*true' <<< "$page_content"; then
        log_info "Method 1: Video found but NOT currently live"
        return 1
    fi
    
    # Extract metadata from page
    local title=""
    title=$(grep -oP '"title"\s*:\s*"\K[^"]+' <<< "$page_content" | head -1 || echo "")
    [[ -z "$title" ]] && title=$(grep -oP '<title>\K[^<]+' <<< "$page_content" | head -1 | sed 's/ - YouTube$//' || echo "")
    
    local channel=""
    channel=$(grep -oP '"ownerChannelName"\s*:\s*"\K[^"]+' <<< "$page_content" | head -1 || echo "")
    [[ -z "$channel" ]] && channel=$(grep -oP '"author"\s*:\s*"\K[^"]+' <<< "$page_content" | head -1 || echo "")
    
    local thumbnail="https://i.ytimg.com/vi/${video_id}/maxresdefault_live.jpg"
    
    # Set global variables
    DETECTED_VIDEO_ID="$video_id"
    DETECTED_TITLE="${title:-Live Stream}"
    DETECTED_CHANNEL="${channel:-Unknown Channel}"
    DETECTED_THUMBNAIL="$thumbnail"
    DETECTED_METHOD="Redirect Check (/live)"
    DETECTED_URL="https://www.youtube.com/watch?v=${video_id}"
    
    log_ok "Method 1: ✅ LIVE DETECTED, ${DETECTED_TITLE}"
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════════
#  METHOD 2: yt-dlp JSON Dump (Reliable, 5-10 seconds)
#  Uses yt-dlp to get stream metadata and check live status
# ═══════════════════════════════════════════════════════════════════════════════

detect_method_2_ytdlp() {
    log_step "Method 2: yt-dlp JSON dump..."
    
    local live_url
    live_url=$(get_live_url)
    local -a cookies_args=()
    
    # Use cookies if available and not explicitly expired
    if [[ -f "cookies.txt" ]] && [[ -s "cookies.txt" ]] && [[ "${COOKIE_STATUS:-}" != "expired" ]]; then
        cookies_args=(--cookies cookies.txt)
    fi
    
    local user_agent
    user_agent=$(rotate_user_agent)
    
    # Try yt-dlp dump-json
    # --ignore-no-formats-error: YouTube's n-challenge may fail but we only need metadata
    local json_output ytdlp_err
    ytdlp_err=$(mktemp)
    json_output=$(timeout 30 yt-dlp \
        --dump-json \
        --no-download \
        --no-playlist \
        --no-check-formats \
        --ignore-no-formats-error \
        --user-agent "$user_agent" \
        --extractor-args "youtube:player_client=web" \
        "${cookies_args[@]}" \
        "$live_url" 2>"$ytdlp_err") || {
        local err_msg
        err_msg=$(tail -3 "$ytdlp_err" 2>/dev/null)
        if _is_botwall_text "$err_msg"; then
            DETECT_BOT_WALL="true"
            log_warn "Method 2: bot wall detected (Sign in to confirm you're not a bot)"
        fi
        log_warn "Method 2: yt-dlp dump-json failed"
        [[ -n "$err_msg" ]] && log_info "  yt-dlp error: ${err_msg}"
        log_info "  URL tried: ${live_url}"
        log_info "  Cookies: ${cookies_args[*]:-none}"
        rm -f "$ytdlp_err"
        return 1
    }
    rm -f "$ytdlp_err"
    
    if [[ -z "$json_output" ]]; then
        log_info "Method 2: No JSON output"
        return 1
    fi
    
    # Check if stream is live (or about to go live as a scheduled premiere)
    local is_live live_status
    is_live=$(echo "$json_output" | jq -r '.is_live // false' 2>/dev/null)
    live_status=$(echo "$json_output" | jq -r '.live_status // "not_live"' 2>/dev/null)
    
    # PREMIERE-AWARE MODE
    # When live_status='is_upcoming', the channel has a SCHEDULED PREMIERE that
    # hasn't started yet. We treat it as "live" so the record step kicks in, 
    # ytarchive --wait will then sit on the URL and grab the very first frame
    # the moment the countdown ends. Without this we'd bail and the streamer
    # would private the VOD before the next poll cycle picks it up.
    # (This was the failure mode on 2026-06-27: SBOyQenrRoM was a premiere,
    # recorder bailed every cycle, streamer privated within seconds of end.)
    # v5 FIX: do NOT treat is_upcoming as live. Treating a scheduled-but-not-
    # started event as "live" made the recorder commit to recording it, so every
    # method failed with "This live event will begin in N minutes" -> recording-
    # failed -> auto-retry -> infinite loop (EGbDB405YSw, 2026-07-26, was never
    # recorded). Now we ONLY record when the event is ACTUALLY live
    # (is_live / live_status==is_live). The workflow auto-wait + 5-min pinger
    # catch the real go-live within ~5 min, which is fine for a live broadcast.
    if [[ "$is_live" != "true" ]] && [[ "$live_status" != "is_live" ]]; then
        if [[ "$live_status" == "is_upcoming" ]]; then
            log_info "Method 2: Event is UPCOMING (scheduled, not live yet) - not recording; workflow keeps polling until go-live"
        else
            log_info "Method 2: Stream is not live (is_live=${is_live}, live_status=${live_status})"
        fi
        return 1
    fi
    if [[ "$live_status" == "is_upcoming" ]]; then
        log_ok "Method 2: Scheduled PREMIERE detected, will wait for go-live with ytarchive --wait"
    fi
    
    # Extract metadata
    local video_id title channel thumbnail
    video_id=$(echo "$json_output" | jq -r '.id // empty' 2>/dev/null)
    title=$(echo "$json_output" | jq -r '.title // "Live Stream"' 2>/dev/null)
    channel=$(echo "$json_output" | jq -r '.channel // .uploader // "Unknown"' 2>/dev/null)
    thumbnail=$(echo "$json_output" | jq -r '.thumbnail // empty' 2>/dev/null)
    
    if [[ -z "$video_id" ]]; then
        log_warn "Method 2: Could not extract video ID"
        return 1
    fi
    
    [[ -z "$thumbnail" ]] && thumbnail="https://i.ytimg.com/vi/${video_id}/maxresdefault_live.jpg"
    
    # Set global variables
    DETECTED_VIDEO_ID="$video_id"
    DETECTED_TITLE="$title"
    DETECTED_CHANNEL="$channel"
    DETECTED_THUMBNAIL="$thumbnail"
    DETECTED_METHOD="yt-dlp JSON Dump"
    DETECTED_URL="https://www.youtube.com/watch?v=${video_id}"
    
    log_ok "Method 2: ✅ LIVE DETECTED, ${DETECTED_TITLE}"
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════════
#  METHOD 3: /streams Tab Scan (Most Thorough, 10-20 seconds)
#  Scans the channel's Streams tab for any currently live video
# ═══════════════════════════════════════════════════════════════════════════════

detect_method_3_streams_tab() {
    log_step "Method 3: Scanning /streams tab..."
    
    local streams_url
    streams_url=$(get_streams_url)
    local user_agent
    user_agent=$(rotate_user_agent)
    
    # Fetch the streams tab
    local bypass_cookie="CONSENT=YES+cb.20230101-00-p0.en+FX+414; SOCS=CAI"
    local cookie_args=(-H "Cookie: ${bypass_cookie}")
    if [[ -f "cookies.txt" ]] && [[ -s "cookies.txt" ]]; then
        cookie_args=(-b "cookies.txt")
    fi
    
    local page_content
    page_content=$(curl -s --max-time 20 \
        -H "User-Agent: ${user_agent}" \
        "${cookie_args[@]}" \
        -H "Accept-Language: en-US,en;q=0.9" \
        -H "Accept: text/html,application/xhtml+xml" \
        "$streams_url" 2>/dev/null) || {
        log_warn "Method 3: Failed to fetch /streams tab"
        return 1
    }
    
    if [[ -z "$page_content" ]]; then
        log_info "Method 3: Empty page response"
        return 1
    fi

    if _is_botwall_text "$page_content"; then
        DETECT_BOT_WALL="true"
        log_warn "Method 3: bot wall detected on the /streams tab"
    fi
    
    # Quickly parse the HTML to find a video tied to the LIVE badge
    # By splitting the HTML at each videoId, we correctly constrain the search to that video's metadata block
    local live_video_id
    live_video_id=$(echo "$page_content" | awk -F'"videoId":"' '{
        for(i=2; i<=NF; i++) {
            vid = substr($i, 1, 11);
            if ($i ~ /"style":"LIVE"/) {
                print vid;
                exit;
            }
        }
    }')
    
    if [[ -z "$live_video_id" ]]; then
        log_info "Method 3: No live streams found on /streams tab"
        return 1
    fi
    
    local video_id="$live_video_id"
    log_info "Method 3: Video ${video_id} is LIVE!"
    
    # Extract title from the video block in the HTML
    local title
    title=$(echo "$page_content" | awk -F'"videoId":"'"$video_id"'"' '{
        split($2, a, "\"text\":\"");
        if (length(a) > 1) {
            split(a[2], b, "\"");
            print b[1];
        }
    }' | head -1)
    [[ -z "$title" ]] && title=$(echo "$page_content" | grep -oP '"title":\{"runs":\[\{"text":"\K[^"]+' | head -1 || true)
    [[ -z "$title" ]] && title="Live Stream"
    
    # Extract channel name from the page
    local channel
    channel=$(echo "$page_content" | grep -oP '"channelName":"\K[^"]+' | head -1 || true)
    [[ -z "$channel" ]] && channel=$(echo "$page_content" | grep -oP '"ownerChannelName":"\K[^"]+' | head -1 || true)
    [[ -z "$channel" ]] && channel=$(echo "$page_content" | grep -oP '"c4TabbedHeaderRenderer".*?"title":"\K[^"]+' | head -1 || true)
    # Fallback: extract from page metadata
    [[ -z "$channel" ]] && channel=$(echo "$page_content" | grep -oP '<link itemprop="name" content="\K[^"]+' | head -1 || true)
    [[ -z "$channel" ]] && channel=$(echo "$page_content" | grep -oP '"author":"\K[^"]+' | head -1 || true)
    [[ -z "$channel" ]] && {
        # Last resort: extract from the URL handle
        local handle
        handle=$(echo "${YOUTUBE_CHANNEL_ID:-}" | grep -oP '@\K[^/]+' || true)
        channel="${handle:-Unknown Channel}"
    }
    
    DETECTED_VIDEO_ID="$video_id"
    DETECTED_TITLE="$title"
    DETECTED_CHANNEL="$channel"
    DETECTED_THUMBNAIL="https://i.ytimg.com/vi/${video_id}/maxresdefault_live.jpg"
    DETECTED_METHOD="Streams Tab Scan"
    DETECTED_URL="https://www.youtube.com/watch?v=${video_id}"
    
    log_ok "Method 3: ✅ LIVE DETECTED, ${DETECTED_TITLE} by ${DETECTED_CHANNEL}"
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════════
#  MAIN DETECTION ORCHESTRATOR
#  Runs all 3 methods sequentially. Stops at first detection.
# ═══════════════════════════════════════════════════════════════════════════════

# ═══════════════════════════════════════════════════════════════════════════════
#  Method 4: RSS FEED (additive fallback, no cookies, very reliable)
#  Resolves the channel UC id, reads the YouTube RSS feed for the newest video,
#  and confirms it is currently live before reporting. Runs only after the
#  primary 3 methods find nothing, so it never overrides existing behavior.
# ═══════════════════════════════════════════════════════════════════════════════
detect_method_4_rss() {
    log_step "Method 4: RSS feed check..."

    local channel_input
    channel_input=$(echo "${YOUTUBE_CHANNEL_ID:-$DEFAULT_CHANNEL_HANDLE}" | tr -d '[:space:]')

    # Resolve a UC… channel id from whatever form we have.
    local cid=""
    if [[ "$channel_input" =~ (UC[a-zA-Z0-9_-]{20,}) ]]; then
        cid="${BASH_REMATCH[1]}"
    else
        local handle="${channel_input##*/}"
        [[ "$handle" != "@"* ]] && handle="@${handle}"
        cid=$(curl -s --max-time 15 "https://www.youtube.com/${handle}" 2>/dev/null \
              | grep -oP '"externalId":"\K[^"]+' | head -1 || true)
        [[ -z "$cid" ]] && cid=$(curl -s --max-time 15 "https://www.youtube.com/${handle}" 2>/dev/null \
              | grep -oP 'channel_id=\K[^"&]+' | head -1 || true)
    fi
    if [[ -z "$cid" ]]; then
        log_info "Method 4: Could not resolve channel id"
        return 1
    fi

    local feed
    feed=$(curl -s --max-time 15 "https://www.youtube.com/feeds/videos.xml?channel_id=${cid}" 2>/dev/null) || {
        log_info "Method 4: RSS fetch failed"
        return 1
    }

    # Newest video id from the feed.
    local video_id
    video_id=$(echo "$feed" | grep -oP '<yt:videoId>\K[^<]+' | head -1 || true)
    if [[ -z "$video_id" ]]; then
        log_info "Method 4: No videos in RSS feed"
        return 1
    fi

    # Confirm this newest video is actually LIVE right now (RSS lists VODs too).
    local ua; ua=$(rotate_user_agent)
    local watch
    watch=$(curl -s --max-time 20 -H "User-Agent: ${ua}" \
        -H "Cookie: CONSENT=YES+cb.20230101-00-p0.en+FX+414; SOCS=CAI" \
        "https://www.youtube.com/watch?v=${video_id}" 2>/dev/null) || true
    if _is_botwall_text "$watch"; then
        DETECT_BOT_WALL="true"
        log_warn "Method 4: bot wall detected on the watch page"
    fi
    # v5 FIX: require isLiveNow (the authoritative "broadcasting now" flag).
    # The loose '"isLive":true' alternative false-positives on UPCOMING scheduled
    # events (the player embed can show isLive:true while waiting), which made
    # Method 4 trigger recording on a not-yet-live event.
    if ! echo "$watch" | grep -qE '"isLiveNow":true|"liveBroadcastDetails":\{"isLiveNow":true'; then
        log_info "Method 4: Newest RSS video (${video_id}) is not live now"
        return 1
    fi

    local title
    title=$(echo "$feed" | grep -oP '<media:title>\K[^<]+' | head -1 || true)
    [[ -z "$title" ]] && title=$(echo "$feed" | grep -oP '<title>\K[^<]+' | sed -n '2p' || true)
    [[ -z "$title" ]] && title="Live Stream"
    local channel
    channel=$(echo "$feed" | grep -oP '<author>\s*<name>\K[^<]+' | head -1 || true)
    [[ -z "$channel" ]] && channel="${CHANNEL_DISPLAY_NAME:-The Muslim Lantern}"

    DETECTED_VIDEO_ID="$video_id"
    DETECTED_TITLE="$title"
    DETECTED_CHANNEL="$channel"
    DETECTED_THUMBNAIL="https://i.ytimg.com/vi/${video_id}/maxresdefault_live.jpg"
    DETECTED_METHOD="RSS Feed"
    DETECTED_URL="https://www.youtube.com/watch?v=${video_id}"

    log_ok "Method 4: ✅ LIVE DETECTED via RSS, ${DETECTED_TITLE} by ${DETECTED_CHANNEL}"
    return 0
}

detect_live_stream() {
    log_header "LIVE STREAM DETECTION"

    local channel="${YOUTUBE_CHANNEL_ID:-$DEFAULT_CHANNEL_HANDLE}"
    log_info "Monitoring channel: ${channel} (${CHANNEL_DISPLAY_NAME:-single channel})"
    log_info "Detection started at: $(now_pkt)"
    log_separator

    if [[ "${FORCE_RECORD:-false}" == "true" ]]; then
        if detect_force_record; then
            _export_detection_results || return 1
            return 0
        fi
        log_warn "FORCE_RECORD failed, falling back to normal live detection"
    fi
    
    # ── Method 1: Redirect Check (fastest) ───────────────────────────────────
    if detect_method_1_redirect; then
        _export_detection_results || return 1
        return 0
    fi
    
    random_sleep 1 3
    
    # ── Method 2: yt-dlp JSON Dump ───────────────────────────────────────────
    if detect_method_2_ytdlp; then
        _export_detection_results || return 1
        return 0
    fi
    
    random_sleep 1 3
    
    # ── Method 3: /streams Tab Scan (most thorough) ──────────────────────────
    if detect_method_3_streams_tab; then
        _export_detection_results || return 1
        return 0
    fi

    random_sleep 1 3

    # ── Method 4: RSS Feed (additive, no-cookie fallback) ────────────────────
    if detect_method_4_rss; then
        _export_detection_results || return 1
        return 0
    fi

    random_sleep 1 3

    # ── Method 5: Real browser player capture (SeleniumBase CDP default) ─────
    # Last resort, and the only method that survives YouTube answering every
    # HTTP client with "Sign in to confirm you're not a bot": a real Chrome on
    # this runner asks the player directly. It also warms the cookie jar that
    # recording Method K reuses seconds later, so a stale YOUTUBE_COOKIES
    # secret cannot make detection blind.
    local browser_mode
    browser_mode="$(browser_assist_mode 2>/dev/null || echo off)"
    if [[ "$browser_mode" == "off" ]]; then
        log_debug "Method 5 skipped (BROWSER_ASSIST=off)"
    elif [[ "${DETECT_BOT_WALL:-false}" != "true" ]] \
        && [[ "$browser_mode" != "first" ]] \
        && [[ "${BROWSER_DETECT_ALWAYS:-false}" != "true" ]]; then
        # Nothing looked bot-walled, so the channel is simply not live. Do not
        # pay for a Chrome launch on every 5-minute poll.
        log_info "Method 5 skipped (no bot wall seen; set BROWSER_DETECT_ALWAYS=true to force)"
    elif ! declare -F browser_detect_live >/dev/null 2>&1; then
        log_debug "Method 5 skipped (helper not loaded)"
    elif ! browser_session_available; then
        log_info "Method 5 skipped (browser stack not installed: $(browser_session_why_unavailable))"
    elif browser_detect_live; then
        _export_detection_results || return 1
        return 0
    fi

    # ── All methods found nothing ────────────────────────────────────────────
    log_separator
    log_info "All detection methods completed, channel is NOT live"
    log_info "Detection completed at: $(now_pkt)"
    
    set_output "is_live" "false"
    set_env "STREAM_IS_LIVE" "false"
    
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════════
#  EXPORT HELPER, Write detection results to GitHub Actions outputs
# ═══════════════════════════════════════════════════════════════════════════════

# C1 (audit 2026-12-26): a recorded ID is only a duplicate when the stream
# is no longer live. A segment that ended on the ~4.5h record budget while
# the stream is still live must record a continuation, not be skipped for
# the rest of the night. Returns 0 = skip, 1 = record.
_duplicate_should_skip() {
    local last_id="${1:-}" detected_id="${2:-}" stream_live="${3:-false}"
    [[ -n "$last_id" && "$last_id" == "$detected_id" && "$stream_live" != "true" ]]
}

_export_detection_results() {
    # ── Duplicate Check ──────────────────────────────────────────────────────
    if [[ "${ENABLE_DUPLICATE_CHECK:-true}" == "true" ]]; then
        local last_id
        last_id=$(github_api_read_content "last_video_id.txt" 2>/dev/null) || last_id=""
        last_id=$(printf '%s' "$last_id" | tr -d '[:space:]')
        if [[ -n "$last_id" && "$last_id" == "$DETECTED_VIDEO_ID" ]]; then
            # Every live-detection method confirms isLiveNow before reaching
            # here, so a same-ID detection is a still-live continuation.
            # Only force_record targets a possibly-ended video; verify it.
            # Never re-probe a confirmed-live stream here: is_stream_still_live
            # false-negatives on WARP IPs and would re-block the continuation.
            local stream_live="true"
            if [[ "$DETECTED_METHOD" == "force_record" ]]; then
                if is_stream_still_live "$DETECTED_VIDEO_ID"; then
                    stream_live="true"
                else
                    stream_live="false"
                fi
            fi
            if _duplicate_should_skip "$last_id" "$DETECTED_VIDEO_ID" "$stream_live"; then
                log_warn "Duplicate Detection: Stream ${DETECTED_VIDEO_ID} already recorded and no longer live. Skipping."
                set_output "is_live" "false"
                set_env "STREAM_IS_LIVE" "false"
                return 0
            fi
            log_warn "Duplicate Detection: Stream ${DETECTED_VIDEO_ID} already has a segment but is STILL LIVE; recording continuation segment."
            set_output "duplicate_continuation" "true"
            set_env "STREAM_DUPLICATE_CONTINUATION" "true"
        fi
    fi
    
    log_separator
    log_ok "═══ LIVE STREAM CONFIRMED ═══"
    log_info "  Video ID  : ${DETECTED_VIDEO_ID}"
    log_info "  Title     : ${DETECTED_TITLE}"
    log_info "  Channel   : ${DETECTED_CHANNEL}"
    log_info "  Method    : ${DETECTED_METHOD}"
    log_info "  URL       : ${DETECTED_URL}"
    log_info "  Thumbnail : ${DETECTED_THUMBNAIL}"
    log_info "  Time      : $(now_pkt)"
    log_separator
    
    # Export to GitHub Actions
    set_output "is_live" "true"
    set_output "video_id" "$DETECTED_VIDEO_ID"
    set_output "stream_title" "$DETECTED_TITLE"
    set_output "channel_name" "$DETECTED_CHANNEL"
    set_output "thumbnail_url" "$DETECTED_THUMBNAIL"
    set_output "detection_method" "$DETECTED_METHOD"
    set_output "stream_url" "$DETECTED_URL"
    set_output "detection_time" "$(now_pkt)"
    
    set_env "STREAM_IS_LIVE" "true"
    set_env "STREAM_VIDEO_ID" "$DETECTED_VIDEO_ID"
    
    # Clean trailing date/time from title (yt-dlp adds "2026-05-16 05:00" to live stream titles)
    local clean_title="$DETECTED_TITLE"
    clean_title=$(echo "$clean_title" | sed 's/[[:space:]]*[0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}[[:space:]]*[0-9]\{2\}:[0-9]\{2\}[[:space:]]*$//')
    clean_title=$(echo "$clean_title" | sed 's/[[:space:]]*[0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}[[:space:]]*$//')
    # Trim trailing whitespace
    clean_title=$(echo "$clean_title" | sed 's/[[:space:]]*$//')
    [[ -z "$clean_title" ]] && clean_title="$DETECTED_TITLE"
    # Append just the date (no time) at the end
    local today_date
    today_date=$(TZ='Asia/Karachi' date '+%Y-%m-%d')
    DETECTED_TITLE="${clean_title} ${today_date}"
    
    set_env "STREAM_TITLE" "$DETECTED_TITLE"
    set_env "STREAM_CHANNEL" "${CHANNEL_DISPLAY_NAME:-${RECORDER_NAME:-$DETECTED_CHANNEL}}"
    set_env "STREAM_THUMBNAIL" "$DETECTED_THUMBNAIL"
    set_env "STREAM_URL" "$DETECTED_URL"
    set_env "STREAM_DETECTION_METHOD" "$DETECTED_METHOD"
    set_env "STREAM_DETECTION_TIME" "$(now_pkt)"
    set_env "STREAM_START_EPOCH" "$(now_epoch)"

    # ── Download thumbnail locally (works for private/unlisted via cookies) ──
    local thumb_dir="${RECORD_DIR:-/tmp/stream-recorder}"
    mkdir -p "$thumb_dir"
    local local_thumb="${thumb_dir}/stream_thumbnail.jpg"

    if [[ -n "$DETECTED_THUMBNAIL" ]]; then
        local dl_args=(-sL --max-time 15 -o "$local_thumb")
        [[ -f "${COOKIES_FILE:-cookies.txt}" ]] && dl_args+=(-b "${COOKIES_FILE:-cookies.txt}")

        if curl "${dl_args[@]}" "$DETECTED_THUMBNAIL" 2>/dev/null && [[ -s "$local_thumb" ]]; then
            local thumb_size
            thumb_size=$(wc -c < "$local_thumb" | tr -d ' ')
            if (( thumb_size > 5000 )); then
                log_ok "Thumbnail downloaded locally (${thumb_size} bytes), will attach to Discord"
                set_env "LOCAL_THUMBNAIL_PATH" "$local_thumb"
            else
                log_warn "Thumbnail too small (placeholder?), trying yt-dlp"
                rm -f "$local_thumb"
            fi
        fi

        # Fallback: use yt-dlp to grab thumbnail (works for private streams)
        if [[ ! -s "$local_thumb" ]] && command -v yt-dlp &>/dev/null; then
            local ytdl_args=(--write-thumbnail --skip-download --convert-thumbnails jpg -o "${thumb_dir}/stream_thumbnail" --no-warnings -q)
            [[ -f "${COOKIES_FILE:-cookies.txt}" ]] && ytdl_args+=(--cookies "${COOKIES_FILE:-cookies.txt}")
            
            if yt-dlp "${ytdl_args[@]}" "https://www.youtube.com/watch?v=${DETECTED_VIDEO_ID}" 2>/dev/null; then
                # yt-dlp saves as stream_thumbnail.jpg
                if [[ -s "$local_thumb" ]]; then
                    log_ok "Thumbnail grabbed via yt-dlp (authenticated)"
                    set_env "LOCAL_THUMBNAIL_PATH" "$local_thumb"
                fi
            fi
        fi
    fi
}

# ═══════════════════════════════════════════════════════════════════════════════
#  QUICK CHECK, Lightweight check if stream is still live (used during recording)
# ═══════════════════════════════════════════════════════════════════════════════

is_stream_still_live() {
    local video_id="${1:-$DETECTED_VIDEO_ID}"
    if [[ -z "$video_id" ]]; then
        return 1
    fi
    
    local user_agent
    user_agent=$(rotate_user_agent)
    local bypass_cookie="CONSENT=YES+cb.20230101-00-p0.en+FX+414; SOCS=CAI"
    local -a curl_cookie_args=(-H "Cookie: ${bypass_cookie}")
    if [[ -f "${COOKIES_FILE:-cookies.txt}" ]] && [[ -s "${COOKIES_FILE:-cookies.txt}" ]]; then
        curl_cookie_args=(-b "${COOKIES_FILE:-cookies.txt}")
    fi
    
    # Method A: Direct video page check with bypass cookies (Fastest & most accurate)
    local video_page="" saw_botwall=false
    video_page=$(curl -s --max-time 15 \
        -H "User-Agent: ${user_agent}" \
        "${curl_cookie_args[@]}" \
        -H "Accept-Language: en-US,en;q=0.9" \
        "https://www.youtube.com/watch?v=${video_id}" 2>/dev/null) || true
    
    if grep -qE '"isLiveNow"\s*:\s*true' <<< "$video_page"; then
        return 0
    fi
    if grep -qE '"isUpcoming"\s*:\s*true' <<< "$video_page"; then
        log_info "Scheduled premiere detected on $video_id, not live yet"
        return 1
    fi
    if [[ -z "$video_page" ]] || _is_botwall_text "$video_page" || grep -qiE '"status"\s*:\s*"LOGIN_REQUIRED"|consent\.youtube\.com' <<< "$video_page"; then
        saw_botwall=true
    fi

    # Method B: Channel /live redirect check (immune to watch-page player bot walls)
    if declare -F get_live_url >/dev/null 2>&1; then
        local live_url final_url
        live_url=$(get_live_url)
        final_url=$(curl -sL -o /dev/null -w '%{url_effective}' --max-time 12 \
            -H "User-Agent: ${user_agent}" \
            "${curl_cookie_args[@]}" \
            "$live_url" 2>/dev/null) || final_url=""
        if [[ "$final_url" == *"$video_id"* ]]; then
            return 0
        fi
    fi

    # Method C: yt-dlp json check across resilient clients (android_vr/mediaconnect/tv_samsung/visionos/mweb/web)
    local -a yt_cookies=()
    if [[ "${PUBLIC_STREAM_ONLY:-false}" != "true" ]] && [[ -f "${COOKIES_FILE:-cookies.txt}" ]] && [[ -s "${COOKIES_FILE:-cookies.txt}" ]]; then
        yt_cookies=(--cookies "${COOKIES_FILE:-cookies.txt}")
    fi
    if command -v yt-dlp >/dev/null 2>&1; then
        local client blob is_live live_status any_json=false
        for client in android_vr mediaconnect tv_samsung visionos mweb web; do
            blob=$(timeout 25 yt-dlp --dump-json --no-download \
                ${yt_cookies[@]+"${yt_cookies[@]}"} \
                --user-agent "$user_agent" \
                --extractor-args "youtube:player_client=${client}" \
                --no-check-formats --ignore-no-formats-error \
                --socket-timeout 15 \
                "https://www.youtube.com/watch?v=${video_id}" 2>/dev/null) || blob=""
            [[ -n "$blob" ]] && any_json=true
            is_live=$(echo "$blob" | jq -r '.is_live // false' 2>/dev/null || echo false)
            live_status=$(echo "$blob" | jq -r '.live_status // "not_live"' 2>/dev/null || echo not_live)
            if [[ "$is_live" == "true" ]] || [[ "$live_status" == "is_live" ]]; then
                return 0
            fi
            if [[ "$live_status" == "is_upcoming" ]]; then
                log_info "Method C (${client}): event upcoming, not live yet"
                return 1
            fi
        done
        [[ "$any_json" == "false" ]] && saw_botwall=true
    fi

    # Method D: Real browser check when HTTP probes hit a bot/login wall on WARP
    if [[ "$saw_botwall" == "true" ]] && declare -F browser_session_available >/dev/null 2>&1 && browser_session_available; then
        if BROWSER_SESSION_MAX_AGE=0 browser_mint_session "https://www.youtube.com/watch?v=${video_id}" >/dev/null 2>&1; then
            if [[ "$(browser_session_jq blocked 2>/dev/null || echo true)" != "true" ]] \
                && [[ "$(browser_session_jq is_live 2>/dev/null || echo false)" == "true" ]]; then
                return 0
            fi
        fi
    fi

    return 1
}

# ═══════════════════════════════════════════════════════════════════════════════
#  ENTRY POINT
# ═══════════════════════════════════════════════════════════════════════════════

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    detect_live_stream
    exit 0
fi
