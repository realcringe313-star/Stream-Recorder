#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  STREAM RECORDER, PREMIUM DISCORD NOTIFICATIONS v3.0                         ║
# ║  7 notification types with rich professional embeds.                         ║
# ║  Built entirely with jq, no heredoc / no backtick bash escaping issues.      ║
# ║                                                                              ║
# ║  All 7 types:                                                                ║
# ║    1. LIVE DETECTED         → ALERTS channel                                 ║
# ║    2. RECORDING COMPLETE     → RECORDINGS channel                            ║
# ║    3. RECORDING FAILED       → ALERTS channel                                ║
# ║    4. WEEKLY SUMMARY         → REPORTS channel                               ║
# ║    5. LINKS REFRESHED        → REPORTS channel                               ║
# ║    6. SYSTEM HEALTH          → REPORTS channel                               ║
# ║    7. COOKIE WARNING         → REPORTS channel                               ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/utils.sh"

# ═══════════════════════════════════════════════════════════════════════════════
#  WEBHOOK ROUTING
# ═══════════════════════════════════════════════════════════════════════════════

get_webhook_url() {
    local type="$1"
    local url=""
    case "$type" in
        alerts)      url="${DISCORD_WEBHOOK_ALERTS:-${DISCORD_WEBHOOK_URL:-}}" ;;
        recordings)  url="${DISCORD_WEBHOOK_RECORDINGS:-${DISCORD_WEBHOOK_URL:-}}" ;;
        refresh)     url="${DISCORD_WEBHOOK_REFRESH:-${DISCORD_WEBHOOK_LINKS:-${DISCORD_WEBHOOK_URL:-}}}" ;;
        reports)     url="${DISCORD_WEBHOOK_REPORTS:-${DISCORD_WEBHOOK_URL:-}}" ;;
        *)           url="${DISCORD_WEBHOOK_URL:-}" ;;
    esac
    echo "$url"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  CORE WEBHOOK SENDER
# ═══════════════════════════════════════════════════════════════════════════════

# Candidate webhooks for a channel: primary first, then fallbacks, deduped.
# A single dead/rotated webhook must not silently eat a failure alert (H8).
_discord_webhook_candidates() {
    local channel_type="$1" primary
    primary=$(get_webhook_url "$channel_type")
    local -a urls=("$primary")
    case "$channel_type" in
        alerts)  urls+=("${DISCORD_WEBHOOK_URL:-}" "${DISCORD_WEBHOOK_REPORTS:-}") ;;
        reports) urls+=("${DISCORD_WEBHOOK_URL:-}" "${DISCORD_WEBHOOK_ALERTS:-}") ;;
        *)       urls+=("${DISCORD_WEBHOOK_URL:-}") ;;
    esac
    local u seen=" "
    for u in "${urls[@]}"; do
        [[ -z "$u" ]] && continue
        case "$seen" in *" $u "*) continue ;; esac
        seen+="$u "
        printf '%s\n' "$u"
    done
}

send_discord_webhook() {
    _discord_rate_limit
    local payload="$1"
    local channel_type="${2:-default}"
    local wait_id_file="${3:-}"
    local -a candidates=()
    mapfile -t candidates < <(_discord_webhook_candidates "$channel_type")

    if (( ${#candidates[@]} == 0 )); then
        log_warn "No Discord webhook for '${channel_type}', skipping embed"
        return 0
    fi

    # ── Repeat-alert suppression (fail-open) ─────────────────────────────────
    # Quota is only CHECKED here; it is consumed in _alert_record_delivery
    # after Discord actually accepts the message (H8: a failed webhook used
    # to burn the day's quota, so the retry that mattered was suppressed).
    local _digest_note=""
    if ! _alert_should_send "$channel_type" "$payload" _digest_note; then
        return 0
    fi
    if [[ -n "$_digest_note" ]]; then
        payload=$(echo "$payload" | jq --arg n "$_digest_note" '
            (.content // "") as $c
            | . + {content: (if ($c | length) > 0 then $c + "\n" + $n else $n end)}' 2>/dev/null) || true
    fi

    # SECURITY: Ping @everyone ONLY for critical alerts (live detected, failures)
    # Recordings-complete notifications are informative, not urgent - don't ping.
    if [[ "$channel_type" == "alerts" ]]; then
        payload=$(echo "$payload" | jq '
            (.content // "") as $c
            | . + {content: (if ($c | length) > 0 then "@everyone\n" + $c else "@everyone" end),
                   allowed_mentions: {parse: ["everyone"]}}')
    fi

    local payload_tmp out_tmp
    payload_tmp=$(mktemp)
    out_tmp=$(mktemp)
    printf '%s' "$payload" > "$payload_tmp"
    local thumb_file="${LOCAL_THUMBNAIL_PATH:-}"
    local max_attempts="${DISCORD_WEBHOOK_ATTEMPTS:-3}"
    [[ "$max_attempts" =~ ^[1-9][0-9]*$ ]] || max_attempts=3
    local retry_delay="${DISCORD_WEBHOOK_RETRY_DELAY_SEC:-2}"
    [[ "$retry_delay" =~ ^[0-9]+$ ]] || retry_delay=2

    local webhook_url req_url http_code attempt delay retry_after
    for webhook_url in "${candidates[@]}"; do
        req_url="$webhook_url"
        [[ -n "$wait_id_file" ]] && req_url="${webhook_url}?wait=true"
        for (( attempt=1; attempt<=max_attempts; attempt++ )); do
            if [[ -n "$thumb_file" && -s "$thumb_file" ]]; then
                http_code=$(curl -s -o "$out_tmp" -w '%{http_code}' \
                    --max-time 30 \
                    -F "payload_json=<${payload_tmp}" \
                    -F "files[0]=@\"${thumb_file}\";filename=thumbnail.jpg;type=image/jpeg" \
                    "$req_url" 2>/dev/null) || http_code="000"
            else
                http_code=$(curl -s -o "$out_tmp" -w '%{http_code}' \
                    --max-time 30 \
                    -H "Content-Type: application/json" \
                    -d "@${payload_tmp}" \
                    "$req_url" 2>/dev/null) || http_code="000"
            fi
            [[ "$http_code" =~ ^[0-9]{3}$ ]] || http_code="000"

            if [[ "$http_code" =~ ^2[0-9]{2}$ ]]; then
                log_ok "Discord notification sent to [${channel_type}] (HTTP ${http_code})"
                if [[ -n "$wait_id_file" ]]; then
                    jq -r '.id // empty' "$out_tmp" > "$wait_id_file" 2>/dev/null || true
                fi
                rm -f "$payload_tmp" "$out_tmp"
                _alert_record_delivery
                return 0
            fi

            log_error "Discord notification FAILED (HTTP ${http_code}, attempt ${attempt}/${max_attempts})"
            # Payload rejected: every candidate would reject it too.
            if [[ "$http_code" == "400" ]]; then
                rm -f "$payload_tmp" "$out_tmp"
                _ALERT_PENDING_KEY=""
                return 1
            fi
            # Dead/rotated webhook: move to the next candidate at once.
            if [[ "$http_code" == "401" || "$http_code" == "403" || "$http_code" == "404" ]]; then
                break
            fi
            if (( attempt < max_attempts )); then
                delay=$(( retry_delay * attempt ))
                if [[ "$http_code" == "429" ]]; then
                    retry_after=$(jq -r '.retry_after // empty' "$out_tmp" 2>/dev/null || true)
                    if [[ "$retry_after" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
                        delay=$(awk -v r="$retry_after" 'BEGIN{d=int(r)+1; if(d>30)d=30; print d}')
                    fi
                fi
                (( delay > 0 )) && sleep "$delay"
            fi
        done
    done

    local err_body
    err_body=$(cat "$out_tmp" 2>/dev/null)
    [[ -n "$err_body" ]] && log_debug "  Discord response: ${err_body:0:300}"
    rm -f "$payload_tmp" "$out_tmp"
    # Delivery never happened: quota stays unspent for the next attempt.
    _ALERT_PENDING_KEY=""
    return 1
}

# Rate-limit guard for Discord API (max 5 req/s per webhook)
_discord_rate_limit() {
    local throttle_file="/tmp/.discord_last_call"
    local last_call=0
    [[ -f "$throttle_file" ]] && last_call=$(cat "$throttle_file" 2>/dev/null || echo 0)
    local now
    now=$(date '+%s')
    local elapsed=$(( now - last_call ))
    if (( elapsed < 1 )); then
        local sleep_time=$(( 1 - elapsed ))
        sleep "$sleep_time"
    fi
    echo "$(date '+%s')" > "$throttle_file" 2>/dev/null || true
}

# ═══════════════════════════════════════════════════════════════════════════════
#  REPEAT-ALERT SUPPRESSION
#  A looping failure (detect→fail→retry) used to fire the same embed every
#  5 minutes and flood Discord (EGbDB405YSw incident class). Policy:
#    • Same alert identity (channel + embed title) may send at most
#      ALERT_MAX_SENDS_PER_DAY (3) times per rolling 24h window.
#    • Further repeats are suppressed; the suppression count rides along on
#      the NEXT allowed alert as a one-line digest note.
#    • State lives in data/alert-state.json (runners are ephemeral — only the
#      repo persists across runs). Unique alerts (per-stream titles) are
#      never affected.
#    • FAILS OPEN: any error reading/parsing state → send the alert. The
#      limiter must never be the reason a real alert is lost.
# ═══════════════════════════════════════════════════════════════════════════════

ALERT_STATE_FILE="data/alert-state.json"
ALERT_MAX_SENDS_PER_DAY="${ALERT_MAX_SENDS_PER_DAY:-3}"
ALERT_WINDOW_SEC=86400

_ALERT_PENDING_KEY=""
_ALERT_PENDING_SUPPRESSED=0

# Check only: never consumes quota. Sets _ALERT_PENDING_* for the delivery
# that follows; _alert_record_delivery consumes quota after a 2xx.
_alert_should_send() {
    local channel_type="$1"
    local payload="$2"
    local -n __ads_note_ref=$3
    __ads_note_ref=""
    _ALERT_PENDING_KEY=""
    _ALERT_PENDING_SUPPRESSED=0

    # Fail-open guards
    command -v jq >/dev/null 2>&1 || return 0
    [[ -n "${GH_PAT:-}" && -n "${GITHUB_REPOSITORY:-}" ]] || return 0

    local title key state now
    title=$(echo "$payload" | jq -r '.embeds[0].title // "notification"' 2>/dev/null) || return 0
    key=$(printf '%s|%s' "$channel_type" "${title:0:120}" | sha1sum 2>/dev/null | cut -c1-12)
    [[ -z "$key" ]] && return 0
    now=$(date '+%s')

    state=$(github_api_read_content "$ALERT_STATE_FILE" 2>/dev/null) || state="{}"
    echo "$state" | jq -e 'type=="object"' >/dev/null 2>&1 || state="{}"

    local entry win_start count suppressed
    entry=$(echo "$state" | jq -r --arg k "$key" '.[$k] // {}' 2>/dev/null)
    win_start=$(echo "$entry"  | jq -r '.window_start // 0' 2>/dev/null)
    count=$(echo "$entry"      | jq -r '.count // 0'       2>/dev/null)
    suppressed=$(echo "$entry" | jq -r '.suppressed // 0'  2>/dev/null)

    # Expired window → fresh start
    if (( now - win_start >= ALERT_WINDOW_SEC )); then
        win_start=$now; count=0; suppressed=0
    fi

    if (( count >= ALERT_MAX_SENDS_PER_DAY )); then
        (( ++suppressed ))
        local new_state
        new_state=$(echo "$state" | jq -c \
            --arg k "$key" --argjson ws "$win_start" --argjson c "$count" \
            --argjson s "$suppressed" --argjson now "$now" '
            . + { ($k): {window_start: $ws, count: $c, suppressed: $s, updated_at: $now} }
            | with_entries(select(.value.updated_at > ($now - 172800)))' 2>/dev/null) || return 0
        github_api_write "$ALERT_STATE_FILE" "$new_state" \
            "Alert state: suppress (${key})" >/dev/null 2>&1 || true
        log_warn "Repeat alert suppressed (${count}/${ALERT_MAX_SENDS_PER_DAY} delivered in window): ${title:0:80}"
        return 1
    fi

    _ALERT_PENDING_KEY="$key"
    _ALERT_PENDING_SUPPRESSED="$suppressed"
    if (( suppressed > 0 )); then
        __ads_note_ref="🔇 ${suppressed} repeat alert(s) suppressed in the last 24h (same title)"
    fi
    return 0
}

# Consume one quota slot, only after Discord accepted the message.
_alert_record_delivery() {
    local key="${_ALERT_PENDING_KEY:-}"
    local had_suppressed="${_ALERT_PENDING_SUPPRESSED:-0}"
    _ALERT_PENDING_KEY=""
    _ALERT_PENDING_SUPPRESSED=0
    [[ -n "$key" ]] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    [[ -n "${GH_PAT:-}" && -n "${GITHUB_REPOSITORY:-}" ]] || return 0

    local state now entry win_start count suppressed new_state
    now=$(date '+%s')
    state=$(github_api_read_content "$ALERT_STATE_FILE" 2>/dev/null) || state="{}"
    echo "$state" | jq -e 'type=="object"' >/dev/null 2>&1 || state="{}"
    entry=$(echo "$state" | jq -r --arg k "$key" '.[$k] // {}' 2>/dev/null)
    win_start=$(echo "$entry"  | jq -r '.window_start // 0' 2>/dev/null)
    count=$(echo "$entry"      | jq -r '.count // 0'       2>/dev/null)
    suppressed=$(echo "$entry" | jq -r '.suppressed // 0'  2>/dev/null)
    if (( now - win_start >= ALERT_WINDOW_SEC )); then
        win_start=$now; count=0; suppressed=0
    fi
    (( ++count ))
    # The digest note rode along on this delivery; don't repeat it.
    (( had_suppressed > 0 )) && suppressed=0
    new_state=$(echo "$state" | jq -c \
        --arg k "$key" --argjson ws "$win_start" --argjson c "$count" \
        --argjson s "$suppressed" --argjson now "$now" '
        . + { ($k): {window_start: $ws, count: $c, suppressed: $s, updated_at: $now} }
        | with_entries(select(.value.updated_at > ($now - 172800)))' 2>/dev/null) || return 0
    github_api_write "$ALERT_STATE_FILE" "$new_state" \
        "Alert state: send (${key})" >/dev/null 2>&1 || true
    return 0
}

patch_discord_webhook() {
    local payload="$1"
    local channel_type="${2:-default}"
    local message_id="$3"
    
    local webhook_url
    webhook_url=$(get_webhook_url "$channel_type")
    
    if [[ -z "$webhook_url" ]] || [[ -z "$message_id" ]] || [[ "$message_id" == "null" ]]; then
        return 1
    fi
    
    local patch_url="${webhook_url}/messages/${message_id}"
    local payload_tmp
    payload_tmp=$(mktemp)
    printf '%s' "$payload" > "$payload_tmp"
    
    local http_code
    http_code=$(curl -s -o /dev/null -w '%{http_code}' \
        -X PATCH \
        --max-time 30 \
        -H "Content-Type: application/json" \
        -d "@${payload_tmp}" \
        "$patch_url" 2>/dev/null)
    
    rm -f "$payload_tmp"
        
    if [[ "$http_code" =~ ^2[0-9]{2}$ ]]; then
        log_ok "Discord message patched successfully [${channel_type}] (HTTP ${http_code})"
        return 0
    fi
    return 1
}

# ═══════════════════════════════════════════════════════════════════════════════
#  NOTIFICATION 1: LIVE STREAM DETECTED
# ═══════════════════════════════════════════════════════════════════════════════

notify_live_detected() {
    log_step "Sending LIVE DETECTED notification..."

    local title="${STREAM_TITLE:-Live Stream}"
    local channel="${STREAM_CHANNEL:-Unknown Channel}"
    local video_url="${STREAM_URL:-}"
    local video_id="${STREAM_VIDEO_ID:-}"
    local thumbnail="${STREAM_THUMBNAIL:-}"
    local method="${STREAM_DETECTION_METHOD:-Unknown}"
    local detect_time="${STREAM_DETECTION_TIME:-$(now_pkt)}"
    local avatar="${AVATAR_URL:-}"
    local dashboard_url="${DASHBOARD_URL:-https://muslim-lantern-archive.vercel.app/}"
    local cookie_status="${COOKIE_STATUS:-unknown}"
    local disk_space="${DISK_SPACE_GB:-N/A}"
    local timestamp
    timestamp=$(now_utc_iso)

    local cookie_icon=""
    [[ "$cookie_status" == "expired" ]]      && cookie_icon=""
    [[ "$cookie_status" == "no_cookies" ]]   && cookie_icon=""
    [[ "$cookie_status" == "check_failed" ]] && cookie_icon=""

    local warp_val="Off"
    [[ "${WARP_CONNECTED:-false}" == "true" ]] && warp_val="Active"

    # Resolve best working thumbnail URL (tests maxres → sd → hq → mq)
    if [[ -n "$video_id" ]]; then
        local resolved_thumb
        resolved_thumb=$(resolve_youtube_thumbnail "$video_id")
        [[ -n "$resolved_thumb" ]] && thumbnail="$resolved_thumb"
        log_info "  Thumbnail resolved: $thumbnail"
    fi

    # If local thumbnail was downloaded (private streams), use Discord attachment
    if [[ -s "${LOCAL_THUMBNAIL_PATH:-}" ]]; then
        thumbnail="attachment://thumbnail.jpg"
        log_info "  Using local thumbnail attachment (private stream)"
    fi

    local payload
    payload=$(jq -n \
        --arg username    "${BOT_USERNAME:-☪️ The Muslim Lantern}" \
        --arg avatar      "$avatar" \
        --arg title       "$title" \
        --arg channel     "$channel" \
        --arg url         "$video_url" \
        --arg thumbnail   "$thumbnail" \
        --arg dtime       "$detect_time" \
        --arg method      "$method" \
        --arg cookie      "${cookie_icon} ${cookie_status}" \
        --arg disk        "${disk_space} GB free" \
        --arg warp        "$warp_val" \
        --arg dash_url    "$dashboard_url" \
        --arg timestamp   "$timestamp" \
        --arg bot_ver     "${RECORDER_VERSION:-3.0.0}" \
        --arg bot_name    "${RECORDER_NAME:-The Muslim Lantern}" \
        --arg repo_url    "https://github.com/${GITHUB_REPOSITORY:-realcringe313-star/Stream-Recorder}" \
        '{
            username:   $username,
            avatar_url: $avatar,
            embeds: [{
                author: {
                    name:     (" LIVE NOW  ─  " + $channel),
                    icon_url: $avatar,
                    url:      $url
                },
                title:       (" " + $title),
                url:         $url,
                description: (
                    "> **STREAM IS LIVE, RECORDING STARTED**\n" +
                    "> \n" +
                    "> A live stream from **" + $channel + "** has been\n" +
                    "> detected and recording is now **active**.\n" +
                    "\n" +
                    "╔══════════════════════════════════════╗\n" +
                    "║  **Recording Engine Active**            ║\n" +
                    "║  7 methods × 3 retries = 21 chances    ║\n" +
                    "║  Triple cloud upload on completion    ║\n" +
                    "╚══════════════════════════════════════╝"
                ),
                color: 16711680,
                image: { url: $thumbnail },
                fields: [
                    { name: "⸻⸻⸻⸻⸻⸻⸻", value: "** System Status**", inline: false },
                    { name: " Detected",      value: $dtime,                inline: true  },
                    { name: " Method",         value: ("`" + $method + "`"), inline: true  },
                    { name: " Cookies",        value: $cookie,              inline: true  },
                    { name: " Disk Free",      value: $disk,                inline: true  },
                    { name: " WARP",           value: $warp,                inline: true  },
                    { name: " Status",        value: "```diff\n+ LIVE, RECORDING IN PROGRESS\n```", inline: false }
                ],
                footer: {
                    text:     ("☪️ " + $bot_name + " v" + $bot_ver + "  ·  Recording in progress…  ·  Made with by Muneeb Ahmad"),
                    icon_url: $avatar
                },
                timestamp: $timestamp
            }],
            components: [
                {
                    type: 1,
                    components: [
                        { type: 2, style: 5, label: "Watch Live", url: $url },
                        { type: 2, style: 5, label: "Dashboard", url: $dash_url },
                        { type: 2, style: 5, label: "Actions", url: ($repo_url + "/actions") }
                    ]
                }
            ]
        }')

    send_discord_webhook "$payload" "alerts"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  NOTIFICATION 2: RECORDING COMPLETE
# ═══════════════════════════════════════════════════════════════════════════════

notify_recording_complete() {
    log_step "Sending RECORDING COMPLETE notification..."

    local title="${STREAM_TITLE:-Live Stream}"
    local channel="${STREAM_CHANNEL:-Unknown Channel}"
    local video_url="${STREAM_URL:-}"
    local thumbnail="${STREAM_THUMBNAIL:-}"
    local video_id="${STREAM_VIDEO_ID:-}"
    local avatar="${AVATAR_URL:-}"
    local dashboard_url="${DASHBOARD_URL:-https://muslim-lantern-archive.vercel.app/}"
    local timestamp
    timestamp=$(now_utc_iso)
    
    # Resolve best working thumbnail
    if [[ -n "$video_id" ]]; then
        local resolved_thumb
        resolved_thumb=$(resolve_youtube_thumbnail "$video_id")
        [[ -n "$resolved_thumb" ]] && thumbnail="$resolved_thumb"
    fi

    # If local thumbnail exists (private streams), use Discord attachment
    if [[ -s "${LOCAL_THUMBNAIL_PATH:-}" ]]; then
        thumbnail="attachment://thumbnail.jpg"
    fi

    local duration_fmt="${RECORD_DURATION_FMT:-N/A}"
    local size_human="${RECORD_SIZE_HUMAN:-N/A}"
    local resolution="${RECORD_RESOLUTION:-N/A}"
    local record_parts="${RECORD_PARTS:-1}"
    local record_date
    record_date=$(TZ='Asia/Karachi' date '+%Y-%m-%d')
    local upload_count="${UPLOAD_SUCCESS_COUNT:-0}"
    local upload_total="${UPLOAD_EXPECTED_COUNT:-3}"
    local upload_elapsed="${UPLOAD_ELAPSED_HUMAN:-N/A}"
    local process_time="${PROCESS_ELAPSED:-N/A}"
    local warp_ip="${WARP_IP:-N/A}"

    # ── HOW was this recorded? (CDP browser / cookies / cookieless client) ──
    # The card used to hide this entirely, so "did it use CDP or cookies?"
    # could only be answered by digging through the workflow log (2026-10-30).
    local record_method="${RECORD_METHOD_DESC:-unknown}"
    local record_tool="${RECORD_METHOD_TOOL:-}"
    local record_auth="${RECORD_METHOD_AUTH:-}"
    # Keep the box line readable and markup-safe.
    local record_method_short="${record_method//\`/}"
    record_method_short="${record_method_short//$'\n'/ }"
    (( ${#record_method_short} > 46 )) && record_method_short="${record_method_short:0:45}…"

    local auth_val="—"
    case "$record_auth" in
        cookieless)   auth_val="🚫 No cookies (cookieless)" ;;
        cookies)      auth_val="🍪 Yes (verified cookie jar)" ;;
        "browser jar") auth_val="🍪 Browser-minted jar (UC mode)" ;;
        "")           auth_val="—" ;;
        *)            auth_val="$record_auth" ;;
    esac

    local method_val="$record_method"
    [[ -n "$record_tool" && "$record_tool" != "unknown" ]] && method_val+=$'\n'"\`${record_tool}\`"

    # Color based on upload success and completeness check
    local is_partial="${RECORD_IS_PARTIAL:-false}"
    local partial_reason="${RECORD_PARTIAL_REASON:-}"
    local chat_span_fmt="${RECORD_CHAT_SPAN_FMT:-}"
    local vod_mega_file="${VOD_MEGA_FILE_LINK:-}"
    local vod_mega_folder="${VOD_MEGA_FOLDER_LINK:-}"
    local main_source="${MAIN_SOURCE:-recording}"
    local recording_backup_mega="${RECORDING_BACKUP_MEGA_LINK:-}"
    local recording_backup_fallback="${RECORDING_BACKUP_FALLBACK_LINKS:-}"
    local vod_rentry="${VOD_RENTRY_URL:-}"
    local vod_pastebin="${VOD_PASTEBIN_URL:-}"

    local color=5763757         # green, all good
    [[ "$upload_count" == "0" ]]                     && color=15158332   # red, all failed
    [[ "$upload_count" != "0" ]] && \
    [[ "$upload_count" != "$upload_total" ]]          && color=16761095   # amber, partial uploads
    [[ "$is_partial" == "true" && "$upload_count" != "0" ]] && color=16761095

    local header_status="✅  ARCHIVED SUCCESSFULLY  ─  "
    [[ "$is_partial" == "true" ]] && header_status="⚠️  PARTIAL RECORDING  ─  "

    local vod_mega_val=""
    if [[ -n "$vod_mega_file" || -n "$vod_mega_folder" ]]; then
        [[ -n "$vod_mega_file" ]] && vod_mega_val+="[VOD File](${vod_mega_file})"
        if [[ -n "$vod_mega_folder" ]]; then
            [[ -n "$vod_mega_val" ]] && vod_mega_val+=" · "
            vod_mega_val+="[VOD Folder](${vod_mega_folder})"
        fi
        [[ -n "$vod_rentry" ]]   && vod_mega_val+=$'\n'"[Rentry VOD Index](${vod_rentry})"
        if [[ -n "$vod_pastebin" ]]; then
            [[ -n "$vod_rentry" ]] && vod_mega_val+=" · " || vod_mega_val+=$'\n'
            vod_mega_val+="[Pastebin](${vod_pastebin})"
        fi
    fi

    # Extract URLs from "PartName|url" semicolon-delimited env vars
    # HD links only (compressed/480p variant removed from pipeline)
    local gofile_url="" pixeldrain_url="" archive_url="" archive_id="" mega_url="" st0807_url="" vikingfile_url=""
    
    if [[ -n "${GOFILE_LINKS:-}" ]]; then
        IFS=';' read -ra _g <<< "${GOFILE_LINKS}"
        for entry in "${_g[@]}"; do
            local _part _link
            _part=$(echo "$entry" | cut -d'|' -f1)
            _link=$(echo "$entry" | cut -d'|' -f2)
            [[ "$_part" == "Compressed" ]] && continue
            if [[ -z "$gofile_url" ]]; then
                gofile_url="$_link"
            fi
        done
    fi
    if [[ -n "${PIXELDRAIN_LINKS:-}" ]]; then
        IFS=';' read -ra _m <<< "${PIXELDRAIN_LINKS}"
        for entry in "${_m[@]}"; do
            local _part _link
            _part=$(echo "$entry" | cut -d'|' -f1)
            _link=$(echo "$entry" | cut -d'|' -f2)
            [[ "$_part" == "Compressed" ]] && continue
            if [[ -z "$pixeldrain_url" ]]; then
                pixeldrain_url="$_link"
            fi
        done
    fi
    if [[ -n "${ARCHIVE_LINKS:-}" ]]; then
        IFS=';' read -ra _a <<< "${ARCHIVE_LINKS}"
        for entry in "${_a[@]}"; do
            local _part _link _id
            _part=$(echo "$entry" | cut -d'|' -f1)
            _link=$(echo "$entry" | cut -d'|' -f2)
            _id=$(echo "$entry" | cut -d'|' -f3)
            [[ "$_part" == "Compressed" ]] && continue
            if [[ -z "$archive_url" ]]; then
                archive_url="$_link"
                archive_id="$_id"
            fi
        done
    fi
    if [[ -n "${MEGA_LINKS:-}" ]]; then
        IFS=';' read -ra _mega <<< "${MEGA_LINKS}"
        for entry in "${_mega[@]}"; do
            local _part _link
            _part=$(echo "$entry" | cut -d'|' -f1)
            _link=$(echo "$entry" | cut -d'|' -f2)
            [[ "$_part" == "Compressed" ]] && continue
            if [[ -z "$mega_url" ]]; then
                mega_url="$_link"
            fi
        done
    fi
    if [[ -n "${ST0807_LINKS:-}" ]]; then
        IFS=';' read -ra _s <<< "${ST0807_LINKS}"
        for entry in "${_s[@]}"; do
            local _part _link
            _part=$(echo "$entry" | cut -d'|' -f1)
            _link=$(echo "$entry" | cut -d'|' -f2)
            [[ "$_part" == "Compressed" ]] && continue
            if [[ -z "$st0807_url" ]]; then
                st0807_url="$_link"
            fi
        done
    fi
    if [[ -n "${VIKINGFILE_LINKS:-}" ]]; then
        IFS=';' read -ra _v <<< "${VIKINGFILE_LINKS}"
        for entry in "${_v[@]}"; do
            local _part _link
            _part=$(echo "$entry" | cut -d'|' -f1)
            _link=$(echo "$entry" | cut -d'|' -f2)
            [[ "$_part" == "Compressed" ]] && continue
            if [[ -z "$vikingfile_url" ]]; then
                vikingfile_url="$_link"
            fi
        done
    fi

    # Live chat: say whether it was archived AND why not when it wasn't.
    # "❌ Not archived" with no reason cost hours of guessing (2026-10-30).
    local chat_status="❌ Not archived"
    [[ -n "${RECORD_CHAT_URL:-}" ]] && chat_status="✅ [Chat Log Available](${RECORD_CHAT_URL})"

    local chat_note=""
    if (( ${RECORD_CHAT_MESSAGES:-0} > 0 )); then
        chat_note="${RECORD_CHAT_MESSAGES} messages"
        [[ -n "${RECORD_CHAT_REPO:-}" ]] && chat_note+=" · in dashboard"
    elif [[ -n "${RECORD_CHAT_REASON:-}" ]]; then
        chat_note="${RECORD_CHAT_REASON}"
    fi
    if [[ -n "$chat_note" ]]; then
        # Discord markdown: strip backticks/newlines so the note can't break it.
        chat_note="${chat_note//\`/}"
        chat_note="${chat_note//$'\n'/ }"
        (( ${#chat_note} > 90 )) && chat_note="${chat_note:0:89}…"
        chat_status+=$'\n'"\`${chat_note}\`"
    fi

    # Build upload status summary line
    local st0807_label="0807.st"
    [[ "$st0807_url" == *dropdrive* ]] && st0807_label="DropDrive"

    local upstatus=""
    upstatus+=$(if [[ -n "$gofile_url" ]]; then echo "Gofile ✅"; else echo "Gofile ❌"; fi)
    upstatus+=" · "
    upstatus+=$(if [[ -n "$pixeldrain_url" ]]; then echo "Pixeldrain ✅"; else echo "Pixeldrain ❌"; fi)
    upstatus+=" · "
    upstatus+=$(if [[ -n "$archive_url" ]]; then echo "Archive.org ✅"; else echo "Archive.org ❌"; fi)
    upstatus+=" · "
    upstatus+=$(if [[ -n "$mega_url" ]]; then echo "MEGA ✅"; else echo "MEGA ❌"; fi)
    upstatus+=" · "
    upstatus+=$(if [[ -n "$st0807_url" ]]; then echo "${st0807_label} ✅"; else echo "${st0807_label} ❌"; fi)
    upstatus+=" · "
    upstatus+=$(if [[ -n "$vikingfile_url" ]]; then echo "VikingFile ✅"; else echo "VikingFile ❌"; fi)
    
    # Compressed/480p variant removed from pipeline, HD-only

    local payload
    payload=$(jq -n \
        --arg username       "${BOT_USERNAME:-☪️ The Muslim Lantern}" \
        --arg avatar         "$avatar" \
        --arg title          "$title" \
        --arg channel        "$channel" \
        --arg video_url      "$video_url" \
        --arg thumbnail      "$thumbnail" \
        --arg duration       "$duration_fmt" \
        --arg size           "$size_human" \
        --arg resolution     "$resolution" \
        --arg date           "$record_date" \
        --arg parts          "$record_parts" \
        --arg uploads        "${upload_count}/${upload_total}" \
        --arg upload_elapsed "$upload_elapsed" \
        --arg process_time   "$process_time" \
        --arg warp_ip        "$warp_ip" \
        --arg record_method  "$record_method_short" \
        --arg method_val     "$method_val" \
        --arg auth_val       "$auth_val" \
        --arg upstatus       "$upstatus" \
        --arg gofile_url       "$gofile_url" \
        --arg pixeldrain_url   "$pixeldrain_url" \
        --arg archive_url      "$archive_url" \
        --arg archive_id       "$archive_id" \
        --arg mega_url         "$mega_url" \
        --arg st0807_label     "$st0807_label" \
        --arg st0807_url       "$st0807_url" \
        --arg vikingfile_url   "$vikingfile_url" \
        --arg chat_status    "$chat_status" \
        --arg header_status  "$header_status" \
        --arg is_partial     "$is_partial" \
        --arg partial_reason "$partial_reason" \
        --arg chat_span_fmt  "$chat_span_fmt" \
        --arg vod_mega_val   "$vod_mega_val" \
        --arg main_source    "$main_source" \
        --arg rec_backup_mega "$recording_backup_mega" \
        --arg rec_backup_fb  "$recording_backup_fallback" \
        --arg dash_url       "$dashboard_url" \
        --arg timestamp      "$timestamp" \
        --arg bot_ver        "${RECORDER_VERSION:-3.0.0}" \
        --arg bot_name       "${RECORDER_NAME:-The Muslim Lantern}" \
        --arg repo_url       "https://github.com/${GITHUB_REPOSITORY:-realcringe313-star/Stream-Recorder}" \
        --argjson color      "$color" \
        '{
            username:   $username,
            avatar_url: $avatar,
            embeds: [
              {
                author: {
                    name:     ($header_status + $channel),
                    url:      $video_url,
                    icon_url: $avatar
                },
                title:       (" " + $title),
                url:         $video_url,
                description: (
                    (if $is_partial == "true" then
                        "> ⚠️ **PARTIAL CAPTURE:** " + (if $partial_reason != "" then $partial_reason else "video is shorter than live chat span" end) + "\n\n"
                    else
                        "> **" + $channel + "** live stream has been **recorded**, **processed**, and\n" +
                        "> **uploaded** to the cloud archive.\n\n"
                    end) +
                    "```ansi\n" +
                    "\u001b[1;32m╔══════════════════════════════════════╗\u001b[0m\n" +
                    "\u001b[1;32m║\u001b[0m   Duration   " + $duration + "\n" +
                    "\u001b[1;32m║\u001b[0m   File Size  " + $size + "\n" +
                    "\u001b[1;32m║\u001b[0m   Resolution " + $resolution + "\n" +
                    "\u001b[1;32m║\u001b[0m   Date       " + $date + "\n" +
                    "\u001b[1;32m║\u001b[0m   Parts      " + $parts + "\n" +
                    "\u001b[1;32m║\u001b[0m   Uploads    " + $uploads + " services\n" +
                    "\u001b[1;32m║\u001b[0m   Method     " + $record_method + "\n" +
                    "\u001b[1;32m╚══════════════════════════════════════╝\u001b[0m\n" +
                    "```"
                ),
                color: $color,
                image: { url: $thumbnail },
                fields: (
                    [
                        { name: "⸻⸻⸻⸻⸻⸻⸻", value: ("** Upload Status**\n" + $upstatus), inline: false },
                        
                        (if ($gofile_url != "" or $pixeldrain_url != "" or $archive_url != "" or $mega_url != "" or $st0807_url != "" or $vikingfile_url != "") then
                            { name: "╔══  HD  ══════════════════════╗", value: ("**Original quality** • " + $size), inline: false }
                        else empty end),
                        (if $gofile_url      != "" then { name: " Gofile",         value: ("[▶️ Watch / Download](" + $gofile_url + ")"),         inline: true } else empty end),
                        (if $pixeldrain_url  != "" then { name: " Pixeldrain",     value: ("[Download](" + $pixeldrain_url + ")"),                inline: true } else empty end),
                        (if $archive_url     != "" then { name: " Archive.org",  value: ("[Permanent Link](" + $archive_url + ")\n`" + $archive_id + "`"), inline: false } else empty end),
                        (if $mega_url        != "" then { name: " MEGA.nz",      value: ("[Download (Permanent)](" + $mega_url + ")"),               inline: true } else empty end),
                        (if $st0807_url      != "" then { name: (" " + $st0807_label), value: ("[Watch / Download](" + $st0807_url + ")"),           inline: true } else empty end),
                        (if $vikingfile_url  != "" then { name: " VikingFile",    value: ("[Download](" + $vikingfile_url + ")"),                   inline: true } else empty end),
                        (if $vod_mega_val    != "" then { name: " 📼 VOD-Only MEGA", value: $vod_mega_val, inline: false } else empty end),
                        (if $main_source == "vod" then { name: " ⭐ Main Source", value: "Real VOD (all links above are VOD links)", inline: false } else empty end),
                        (if $rec_backup_mega != "" then { name: " 🎥 Recording Backup (MEGA only)", value: ("[Recording Backup](" + $rec_backup_mega + ")"), inline: false } else empty end),
                        (if $rec_backup_fb != "" then { name: " 🎥 Recording Backup (fallback links)", value: $rec_backup_fb, inline: false } else empty end),
                        (if $is_partial == "true" then { name: " ⚠️ Capture Check", value: ("Video `" + $duration + "` vs Live Chat `" + (if $chat_span_fmt != "" then $chat_span_fmt else "longer" end) + "` — VOD rescue attempted"), inline: false } else empty end),
                        
                        
                        (if ($gofile_url == "" and $pixeldrain_url == "" and $archive_url == "" and $mega_url == "" and $st0807_url == "" and $vikingfile_url == "") then
                            { name: "❌  Downloads",  value: "All cloud uploads failed, files may be lost. Check workflow logs.", inline: false }
                        else empty end),
                        { name: "⸻⸻⸻⸻⸻⸻⸻", value: "** Additional Info**", inline: false },
                        { name: " Recorded via", value: $method_val,     inline: true },
                        { name: " Cookies",      value: $auth_val,       inline: true },
                        { name: " Live Chat",    value: $chat_status,   inline: true },
                        { name: " Original",     value: ("[Watch on YT](" + $video_url + ")"), inline: true },
                        { name: " Upload Time",  value: $upload_elapsed, inline: true },
                        { name: " Process Time", value: $process_time,   inline: true },
                        { name: " WARP IP",      value: $warp_ip,       inline: true }
                    ]
                ),
                footer: {
                    text:     ("☪️ " + $bot_name + " v" + $bot_ver + "  ·  Permanently Archived  ·  Made with by Muneeb Ahmad"),
                    icon_url: $avatar
                },
                timestamp: $timestamp
              }
            ],
            components: [
                {
                    type: 1,
                    components: (
                        [
                            (if $pixeldrain_url != "" then { type: 2, style: 5, label: "Pixeldrain", url: $pixeldrain_url } else empty end),
                            (if $gofile_url != "" then { type: 2, style: 5, label: "Gofile", url: $gofile_url } else empty end),
                            { type: 2, style: 5, label: "Watch Original", url: $video_url },
                            { type: 2, style: 5, label: "Dashboard", url: $dash_url }
                        ]
                    )
                },
                (if $archive_url != "" then
                {
                    type: 1,
                    components: [
                        { type: 2, style: 5, label: "Archive.org (Permanent)", url: $archive_url }
                    ]
                } else empty end),
                (if $mega_url != "" then
                {
                    type: 1,
                    components: [
                        { type: 2, style: 5, label: "MEGA.nz (Permanent)", url: $mega_url }
                    ]
                } else empty end),
                (if ($st0807_url != "" or $vikingfile_url != "") then
                {
                    type: 1,
                    components: (
                        [
                            (if $st0807_url != "" then { type: 2, style: 5, label: "0807.st", url: $st0807_url } else empty end),
                            (if $vikingfile_url != "" then { type: 2, style: 5, label: "VikingFile", url: $vikingfile_url } else empty end)
                        ]
                    )
                } else empty end)
            ]
        }')

    # Capture Message ID
    local id_file
    id_file=$(mktemp)
    if send_discord_webhook "$payload" "recordings" "$id_file"; then
        local msg_id
        msg_id=$(cat "$id_file" 2>/dev/null || echo "")
        rm -f "$id_file"
        if [[ -n "$msg_id" ]]; then
            export RECORD_DISCORD_MSG_ID="$msg_id"
        fi
    else
        rm -f "$id_file"
    fi
}

# ═══════════════════════════════════════════════════════════════════════════════
#  NOTIFICATION 3: RECORDING FAILED
# ═══════════════════════════════════════════════════════════════════════════════

notify_recording_failed() {
    log_step "Sending RECORDING FAILED notification..."

    local reason="${1:-Unknown error}"
    local retry_info="${2:-Auto-retry scheduled}"
    local title="${STREAM_TITLE:-Live Stream}"
    local channel="${STREAM_CHANNEL:-Unknown Channel}"
    local video_url="${STREAM_URL:-}"
    local thumbnail="${STREAM_THUMBNAIL:-}"
    local video_id="${STREAM_VIDEO_ID:-}"
    local avatar="${AVATAR_URL:-}"
    local dashboard_url="${DASHBOARD_URL:-https://muslim-lantern-archive.vercel.app/}"
    local timestamp
    timestamp=$(now_utc_iso)
    
    # Resolve best working thumbnail
    if [[ -n "$video_id" ]]; then
        local resolved_thumb
        resolved_thumb=$(resolve_youtube_thumbnail "$video_id")
        [[ -n "$resolved_thumb" ]] && thumbnail="$resolved_thumb"
    fi

    # If local thumbnail exists (private streams), use Discord attachment
    if [[ -s "${LOCAL_THUMBNAIL_PATH:-}" ]]; then
        thumbnail="attachment://thumbnail.jpg"
    fi
    
    local fail_time
    fail_time=$(now_pkt)

    local payload
    payload=$(jq -n \
        --arg username    "${BOT_USERNAME:-☪️ The Muslim Lantern}" \
        --arg avatar      "$avatar" \
        --arg title       "$title" \
        --arg url         "$video_url" \
        --arg channel     "$channel" \
        --arg thumbnail   "$thumbnail" \
        --arg reason      "$reason" \
        --arg retry_info  "$retry_info" \
        --arg fail_time   "$fail_time" \
        --arg dash_url    "$dashboard_url" \
        --arg timestamp   "$timestamp" \
        --arg bot_ver     "${RECORDER_VERSION:-3.0.0}" \
        --arg bot_name    "${RECORDER_NAME:-The Muslim Lantern}" \
        '{
            username:   $username,
            avatar_url: $avatar,
            embeds: [{
                author: {
                    name:     ("❌  RECORDING FAILED  ·  " + $channel),
                    url:      $url,
                    icon_url: $avatar
                },
                title:       $title,
                url:         $url,
                description: (
                    "**" + $channel + "** was live but the recording failed after exhausting all methods and retries.\n\n" +
                    "> ⚠️ **" + $reason + "**\n\n" +
                    "Files on disk (if any) were NOT uploaded. Check the workflow logs for full details."
                ),
                color: 15158332,
                thumbnail: { url: $thumbnail },
                fields: [
                    { name: " Failed At",    value: $fail_time,    inline: true  },
                    { name: " Retry Status", value: $retry_info,   inline: true  },
                    { name: " Dashboard",    value: ("[View Archive →](" + $dash_url + ")"), inline: false }
                ],
                footer: {
                    text:     ("☪️ " + $bot_name + " v" + $bot_ver + "  ·  Auto-retry dispatched  ·  Made with by Muneeb Ahmad"),
                    icon_url: $avatar
                },
                timestamp: $timestamp
            }]
        }
        # Discord 400s on empty avatar/thumbnail/icon URLs (2026-12-24 alert lost)
        | if .avatar_url == "" then del(.avatar_url) else . end
        | .embeds |= map(
            if .author.icon_url == "" then del(.author.icon_url) else . end
            | if .footer.icon_url == "" then del(.footer.icon_url) else . end
            | if (.thumbnail.url == "" or (.thumbnail.url | startswith("attachment://"))) then del(.thumbnail) else . end
          )')

    # H8: failures ping. Header always said ALERTS; code sent reports,
    # where the @everyone ping never fires.
    send_discord_webhook "$payload" "alerts"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  NOTIFICATION 4: WEEKLY SUMMARY
# ═══════════════════════════════════════════════════════════════════════════════

notify_weekly_summary() {
    log_step "Sending WEEKLY SUMMARY notification..."

    local total_streams="${LIFETIME_TOTAL_STREAMS:-0}"
    local total_hours="${LIFETIME_TOTAL_HOURS:-0}"
    local total_gb="${LIFETIME_TOTAL_GB:-0}"
    local week_streams="${WEEK_STREAMS:-${WEEKLY_TOTAL_STREAMS:-0}}"
    local week_hours="${WEEK_HOURS:-${WEEKLY_TOTAL_HOURS:-0}}"
    local week_gb="${WEEK_GB:-${WEEKLY_TOTAL_GB:-0}}"
    local avg_duration="${WEEKLY_AVG_DURATION:-${LIFETIME_AVG_DURATION:-0}}"
    local streams_list="${WEEKLY_STREAMS_LIST:-*No streams this week*}"
    local avatar="${AVATAR_URL:-}"
    local timestamp
    timestamp=$(now_utc_iso)
    
    # Calculate dynamically string dates for "Apr 13, Apr 17, 2026"
    local start_date
    start_date=$(date -d "7 days ago" '+%b %d' 2>/dev/null || date -v-7d '+%b %d' 2>/dev/null || echo "1 Week Ago")
    local end_date
    end_date=$(date '+%b %d, %Y')
    
    local greeting="No Activity"
    local status="No streams recorded this week "
    if [[ "$week_streams" != "0" ]]; then
        greeting="Great Week"
        status="${week_streams} streams successfully archived."
    fi
    if [[ -n "$streams_list" && "$streams_list" != *"No streams"* ]]; then
        status="${streams_list}"
    fi

    local payload
    payload=$(jq -n \
        --arg username       "${BOT_USERNAME:-☪️ The Muslim Lantern}" \
        --arg avatar         "$avatar" \
        --arg total_streams  "$total_streams" \
        --arg total_hours    "$total_hours" \
        --arg total_gb       "$total_gb" \
        --arg week_streams   "$week_streams" \
        --arg week_hours     "$week_hours" \
        --arg week_gb        "$week_gb" \
        --arg avg_duration   "$avg_duration" \
        --arg date_range     "${start_date}, ${end_date}" \
        --arg greeting       "$greeting" \
        --arg status         "$status" \
        --arg timestamp      "$timestamp" \
        --arg bot_ver        "${RECORDER_VERSION:-3.0.0}" \
        --arg bot_name       "${RECORDER_NAME:-The Muslim Lantern}" \
        '{
            username:   $username,
            avatar_url: $avatar,
            embeds: [{
                author: {
                    name:     "The Muslim Lantern • Weekly Report",
                    icon_url: $avatar
                },
                title: (" WEEKLY PERFORMANCE REPORT\n" + $date_range),
                description: (
                    $greeting + ", Here'\''s your automated recording system'\''s weekly performance breakdown.\n\n" +
                    "━━━━━ This Week ━━━━━\n" + 
                    " **Streams**\n" + $week_streams + " recorded\n" +
                    " **Hours**\n" + $week_hours + "h captured\n" +
                    " **Storage**\n" + $week_gb + " GB saved\n" +
                    " **Avg Duration**\n" + $avg_duration + "h per stream\n" +
                    " **Uploads**\nAll links active ✅\n" +
                    " **System**\nOperational\n\n" +
                    
                    "━━━━━ Recordings ━━━━━\n" +
                    " **This Week'\''s Streams**\n" + $status + "\n\n" +
                    
                    "━━━━━ All-Time Stats ━━━━━\n" +
                    " **Total Streams**\n" + $total_streams + "\n" +
                    " **Total Hours**\n" + $total_hours + "h\n" +
                    " **Total Storage**\n" + $total_gb + " GB\n"
                ),
                color: 5793522,
                footer: {
                    text:     ("☪️ " + $bot_name + " v" + $bot_ver + "  ·  Weekly Report  ·  Made with by Muneeb Ahmad"),
                    icon_url: $avatar
                },
                timestamp: $timestamp
            }]
        }')

    send_discord_webhook "$payload" "reports"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  NOTIFICATION 5: LINKS REFRESHED
# ═══════════════════════════════════════════════════════════════════════════════

notify_links_refreshed() {
    log_step "Sending LINKS REFRESHED notification..."

    local checked="${REFRESH_CHECKED:-0}"
    local active="${REFRESH_ACTIVE:-0}"
    local expired="${REFRESH_EXPIRED:-0}"
    local avatar="${AVATAR_URL:-}"
    local dashboard_url="${DASHBOARD_URL:-https://muslim-lantern-archive.vercel.app/}"
    local timestamp
    timestamp=$(now_utc_iso)
    local refresh_time
    refresh_time=$(now_pkt)

    local status_icon="✅"
    [[ "${expired:-0}" != "0" ]] && status_icon="⚠️"

    local payload
    payload=$(jq -n \
        --arg username    "${BOT_USERNAME:-☪️ The Muslim Lantern}" \
        --arg avatar      "$avatar" \
        --arg checked     "$checked" \
        --arg active      "$active" \
        --arg expired     "$expired" \
        --arg status_icon "$status_icon" \
        --arg rtime       "$refresh_time" \
        --arg dash_url    "$dashboard_url" \
        --arg timestamp   "$timestamp" \
        --arg bot_ver     "${RECORDER_VERSION:-3.0.0}" \
        --arg bot_name    "${RECORDER_NAME:-The Muslim Lantern}" \
        '{
            username:   $username,
            avatar_url: $avatar,
            embeds: [{
                author: {
                    name:     (" LINKS REFRESHED  ·  " + $status_icon),
                    icon_url: $avatar
                },
                title:       "Download Link Health Check",
                description: (
                    "Periodic link refresh complete. All download links have been pinged to prevent expiry.\n\n" +
                    "> **Gofile**, Expires after 10 days of inactivity (10 MB real download ping every 5 days)\n" +
                    "> **Pixeldrain**, Expires after 60 days of inactivity (10% download monthly)\n" +
                    "> **DropDrive (0807.st)**, Expires after ~30 days of inactivity (auto-repaired if expired)\n" +
                    "> **VikingFile**, check-file verified + auto-repaired if expired\n" +
                    "> **Archive.org**, Permanently safely archived"
                ),
                color: 5763757,
                fields: [
                    { name: " Links Checked",   value: ("`" + $checked + "`"),   inline: true  },
                    { name: "✅  Active Links",    value: ("`" + $active + "`"),    inline: true  },
                    { name: "❌  Expired Links",   value: ("`" + $expired + "`"),   inline: true  },
                    { name: " Refreshed At",    value: $rtime,                   inline: false }
                ],
                footer: {
                    text:     ("☪️ " + $bot_name + " v" + $bot_ver + "  ·  Link Refresh  ·  Made with by Muneeb Ahmad"),
                    icon_url: $avatar
                },
                timestamp: $timestamp
            }]
        }')

    send_discord_webhook "$payload" "refresh"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  NOTIFICATION 6a: DISK / SYSTEM ALERT (alerts channel)
# ═══════════════════════════════════════════════════════════════════════════════

notify_system_health() {
    local alert_type="${1:-health}"
    local alert_msg="${2:-}"

    if [[ "$alert_type" == "disk_low" && -n "$alert_msg" ]]; then
        log_step "Sending DISK LOW alert..."
        local avatar="${AVATAR_URL:-}"
        local timestamp
        timestamp=$(now_utc_iso)
        local payload
        payload=$(jq -n \
            --arg username "${BOT_USERNAME:-☪️ The Muslim Lantern}" \
            --arg avatar "$avatar" \
            --arg msg "$alert_msg" \
            --arg time "$(now_pkt)" \
            --arg timestamp "$timestamp" \
            --arg bot_ver "${RECORDER_VERSION:-3.0.0}" \
            --arg bot_name "${RECORDER_NAME:-The Muslim Lantern}" \
            '{
                username: $username,
                avatar_url: $avatar,
                embeds: [{
                    title: "⚠️ Disk Space Too Low",
                    description: $msg,
                    color: 15105570,
                    fields: [{ name: "Time", value: $time, inline: true }],
                    footer: { text: ("☪️ " + $bot_name + " v" + $bot_ver) },
                    timestamp: $timestamp
                }]
            }')
        send_discord_webhook "$payload" "alerts"
        return 0
    fi

    _notify_system_health_check
}

_notify_system_health_check() {
    log_step "Sending SYSTEM HEALTH notification..."

    local disk_space="${DISK_SPACE_GB:-N/A}"
    local cookie_status="${COOKIE_STATUS:-unknown}"
    local warp="${WARP_CONNECTED:-false}"
    local avatar="${AVATAR_URL:-}"
    local dashboard_url="${DASHBOARD_URL:-https://muslim-lantern-archive.vercel.app/}"
    local timestamp
    timestamp=$(now_utc_iso)
    local check_time
    check_time=$(now_pkt)

    local cookie_icon="Valid"
    [[ "$cookie_status" == "expired" ]]      && cookie_icon="Expired"
    [[ "$cookie_status" == "no_cookies" ]]   && cookie_icon="None"
    [[ "$cookie_status" == "check_failed" ]] && cookie_icon="Unknown"

    local warp_val="Off"
    [[ "$warp" == "true" ]] && warp_val="Connected"

    local yt_dlp_ver
    yt_dlp_ver=$(yt-dlp --version 2>/dev/null || echo "N/A")

    local payload
    payload=$(jq -n \
        --arg username    "${BOT_USERNAME:-☪️ The Muslim Lantern}" \
        --arg avatar      "$avatar" \
        --arg disk        "${disk_space} GB" \
        --arg cookie_icon "$cookie_icon" \
        --arg warp_val    "$warp_val" \
        --arg yt_dlp_ver  "$yt_dlp_ver" \
        --arg check_time  "$check_time" \
        --arg dash_url    "$dashboard_url" \
        --arg timestamp   "$timestamp" \
        --arg bot_ver     "${RECORDER_VERSION:-3.0.0}" \
        --arg bot_name    "${RECORDER_NAME:-The Muslim Lantern}" \
        '{
            username:   $username,
            avatar_url: $avatar,
            embeds: [{
                author: {
                    name:     " SYSTEM HEALTH CHECK",
                    icon_url: $avatar
                },
                title:       "Recorder System Status",
                description: "Automated health check results for the stream recorder bot.",
                color: 10181046,
                fields: [
                    { name: " Disk Space",   value: $disk,           inline: true  },
                    { name: " Cookies",       value: $cookie_icon,    inline: true  },
                    { name: " WARP",          value: $warp_val,       inline: true  },
                    { name: " yt-dlp",        value: ("`" + $yt_dlp_ver + "`"),  inline: true  },
                    { name: " Checked At",    value: $check_time,     inline: false },
                    { name: " Dashboard",     value: ("[Open Archive →](" + $dash_url + ")"), inline: false }
                ],
                footer: {
                    text:     ("☪️ " + $bot_name + " v" + $bot_ver + "  ·  System Health  ·  Made with by Muneeb Ahmad"),
                    icon_url: $avatar
                },
                timestamp: $timestamp
            }]
        }')

    send_discord_webhook "$payload" "reports"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  NOTIFICATION 7: COOKIE WARNING
# ═══════════════════════════════════════════════════════════════════════════════

notify_cookie_warning() {
    log_step "Sending COOKIE WARNING notification..."

    local status="${1:-expired}"
    local days_old="${2:-unknown}"
    local avatar="${AVATAR_URL:-}"
    local dashboard_url="${DASHBOARD_URL:-https://muslim-lantern-archive.vercel.app/}"
    local timestamp
    timestamp=$(now_utc_iso)
    local warn_time
    warn_time=$(now_pkt)

    local warn_title="Cookies Expired, Action Required"
    local warn_desc="Your YouTube cookies have **expired or failed verification**. Live recording may fail until they are renewed."
    local warn_color=15158332
    local field_label=" Cookie Age"
    local field_value="${days_old} days"
    if [[ "$status" == "warning" ]]; then
        warn_title="Cookie Age Warning, Update Soon"
        warn_desc="Your YouTube cookies are getting old (**${days_old} days**). They may expire soon. Update them proactively to avoid missed recordings."
        warn_color=16744448
    elif [[ "$status" == "expiring" ]]; then
        warn_title="Cookie Expiry Warning, Update Soon"
        warn_desc="Your YouTube cookies are close to their browser expiry (**${days_old}**). Refresh them now to avoid missing a live stream."
        warn_color=16744448
        field_label=" Expires In"
        field_value="$days_old"
    elif [[ "$status" == "unverified" ]]; then
        warn_title="Cookie Verification Warning"
        warn_desc="The cookie file exists, but GitHub Actions could not verify a logged-in YouTube session. Recording will continue, but you should refresh cookies if detection fails."
        warn_color=16744448
        field_label="⚠️  Verification"
        field_value="$days_old"
    fi

    local payload
    payload=$(jq -n \
        --arg username    "${BOT_USERNAME:-☪️ The Muslim Lantern}" \
        --arg avatar      "$avatar" \
        --arg warn_title  "$warn_title" \
        --arg warn_desc   "$warn_desc" \
        --arg status      "$status" \
        --arg days_old    "$days_old" \
        --arg field_label "$field_label" \
        --arg field_value "$field_value" \
        --arg warn_time   "$warn_time" \
        --arg timestamp   "$timestamp" \
        --arg bot_ver     "${RECORDER_VERSION:-3.0.0}" \
        --arg bot_name    "${RECORDER_NAME:-The Muslim Lantern}" \
        --arg color       "$warn_color" \
        '{
            username:   $username,
            avatar_url: $avatar,
            embeds: [{
                author: {
                    name:     (" COOKIE ALERT  ·  " + $status),
                    icon_url: $avatar
                },
                title:       $warn_title,
                description: $warn_desc,
                color: ($color | tonumber),
                fields: [
                    { name: $field_label,        value: ("`" + $field_value + "`"),   inline: true  },
                    { name: "⚠️  Status",        value: ("`" + $status + "`"),         inline: true  },
                    { name: " Alert At",       value: $warn_time,                   inline: true  },
                    {
                        name:  " How to Fix (3 steps)",
                        value: (
                            "**1.** Open Chrome/Kiwi → YouTube → sign in\n" +
                            "**2.** Use *Get cookies.txt LOCALLY* extension → Export\n" +
                            "**3.** Copy ALL text → paste into **YOUTUBE_COOKIES** secret (RAW text, NOT base64)\n\n" +
                            "*Go to: GitHub → Settings → Secrets → Actions → YOUTUBE_COOKIES*"
                        ),
                        inline: false
                    }
                ],
                footer: {
                    text:     ("☪️ " + $bot_name + " v" + $bot_ver + "  ·  ⚠️ UPDATE COOKIES  ·  Made with by Muneeb Ahmad"),
                    icon_url: $avatar
                },
                timestamp: $timestamp
            }]
        }')

    # Route cookie warnings to the reports/updates channel (per config.env) so
    # they don't clutter the live-stream alerts/announcement channel.
    send_discord_webhook "$payload" "reports"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  ENTRY POINT
# ═══════════════════════════════════════════════════════════════════════════════

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    case "${1:-}" in
        live_detected)      notify_live_detected ;;
        recording_complete) notify_recording_complete ;;
        recording_failed)   notify_recording_failed "${2:-}" "${3:-}" ;;
        weekly_summary)     notify_weekly_summary ;;
        links_refreshed)    notify_links_refreshed ;;
        system_health)      notify_system_health ;;
        cookie_warning)     notify_cookie_warning "${2:-expired}" "${3:-unknown}" ;;
        *)
            echo "Usage: $0 {live_detected|recording_complete|recording_failed|weekly_summary|links_refreshed|system_health|cookie_warning}"
            exit 1
            ;;
    esac
fi
