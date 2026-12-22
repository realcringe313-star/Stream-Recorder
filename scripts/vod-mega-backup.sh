#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  VOD-ONLY MEGA BACKUP & CHAT-SPAN PARTIAL DETECTOR                           ║
# ║  1. Compares recorded video duration against live chat span (max(t)-min(t)). ║
# ║  2. Flags shorter captures as RECORD_IS_PARTIAL=true for Discord ⚠️ PARTIAL. ║
# ║  3. Races to grab the YouTube VOD with ZERO initial sleep (before streamer   ║
# ║     privates it) — even when the live capture succeeded in full.             ║
# ║  4. Uploads VODs ONLY to the dedicated rclone MEGA pool folder               ║
# ║     `The_Muslim_Lantern_VODs` (never to Archive.org/Gofile/Pixeldrain/TG).   ║
# ║  5. Saves links to data/vod_mega_archive.json, Rentry, and Pastebin.         ║
# ╚══════════════════════════════════════════════════════════════════════════════╝
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/utils.sh
source "$SCRIPT_DIR/utils.sh"

VOD_MEGA_FOLDER="${VOD_MEGA_FOLDER:-The_Muslim_Lantern_VODs}"
VOD_RCLONE_CONF="${VOD_RCLONE_CONF:-/tmp/rclone_vod_pool.conf}"
VOD_RCLONE_UNION="${VOD_RCLONE_UNION:-vod_pool}"
VOD_ARCHIVE_INDEX="${VOD_ARCHIVE_INDEX:-data/vod_mega_archive.json}"
PARTIAL_TOLERANCE_SEC="${PARTIAL_TOLERANCE_SEC:-120}"
PARTIAL_MIN_CHAT_SEC="${PARTIAL_MIN_CHAT_SEC:-300}"
PARTIAL_MIN_CHAT_MSGS="${PARTIAL_MIN_CHAT_MSGS:-20}"

# Echo "<span_sec_int>|<msg_count>" from compact chat.json or raw chat.raw.jsonl
chat_span_stats() {
    local chat_json="${1:-}"
    local chat_jsonl="${2:-}"
    python3 - "$chat_json" "$chat_jsonl" <<'PY' 2>/dev/null || echo "0|0"
import json, sys
from pathlib import Path

def stats_from_compact(path: Path):
    if not path.is_file() or path.stat().st_size == 0:
        return 0, 0
    data = json.loads(path.read_text(encoding="utf-8", errors="replace"))
    msgs = data.get("messages") if isinstance(data, dict) else data
    if not isinstance(msgs, list) or not msgs:
        return 0, 0
    ts = [float(m["t"]) for m in msgs if isinstance(m, dict) and isinstance(m.get("t"), (int, float))]
    if not ts:
        return 0, len(msgs)
    return int(round(max(ts) - min(ts))), len(msgs)

def stats_from_jsonl(path: Path):
    if not path.is_file() or path.stat().st_size == 0:
        return 0, 0
    ts = []
    count = 0
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except Exception:
            continue
        count += 1
        t = obj.get("t") if isinstance(obj, dict) else None
        if isinstance(t, (int, float)):
            ts.append(float(t))
    if not ts:
        return 0, count
    return int(round(max(ts) - min(ts))), count

c_json = Path(sys.argv[1]) if sys.argv[1] else Path("/nonexistent")
c_jsonl = Path(sys.argv[2]) if sys.argv[2] else Path("/nonexistent")

best_span, best_cnt = 0, 0
for fn, p in ((stats_from_compact, c_json), (stats_from_jsonl, c_jsonl)):
    try:
        sp, cnt = fn(p)
        if sp > best_span or (sp == best_span and cnt > best_cnt):
            best_span, best_cnt = sp, cnt
    except Exception:
        pass
print(f"{best_span}|{best_cnt}")
PY
}

_video_duration_sec() {
    local file="$1"
    [[ -s "$file" ]] || { echo 0; return 0; }
    local d=""
    if command -v ffprobe >/dev/null 2>&1; then
        d=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$file" 2>/dev/null | head -1 || true)
    fi
    d="${d%.*}"
    [[ "$d" =~ ^[0-9]+$ ]] && echo "$d" || echo 0
}

# Sets globals: RECORD_IS_PARTIAL, RECORD_PARTIAL_REASON, RECORD_CHAT_SPAN_SEC,
# RECORD_CHAT_SPAN_FMT, RECORD_VIDEO_DUR_SEC. Returns 0 when partial, 1 when full/unknown.
check_partial_against_chat() {
    local video_file="$1"
    local chat_json="${2:-}"
    local chat_jsonl="${3:-}"

    RECORD_IS_PARTIAL="false"
    RECORD_PARTIAL_REASON=""
    RECORD_CHAT_SPAN_SEC=0
    RECORD_CHAT_SPAN_FMT=""
    RECORD_VIDEO_DUR_SEC=$(_video_duration_sec "$video_file")

    local stats span_sec msg_count
    stats=$(chat_span_stats "$chat_json" "$chat_jsonl")
    span_sec="${stats%%|*}"
    msg_count="${stats##*|}"
    [[ "$span_sec" =~ ^[0-9]+$ ]] || span_sec=0
    [[ "$msg_count" =~ ^[0-9]+$ ]] || msg_count=0

    RECORD_CHAT_SPAN_SEC="$span_sec"
    (( span_sec > 0 )) && RECORD_CHAT_SPAN_FMT="$(format_duration "$span_sec")"

    if (( msg_count >= PARTIAL_MIN_CHAT_MSGS )) \
        && (( span_sec >= PARTIAL_MIN_CHAT_SEC )) \
        && (( RECORD_VIDEO_DUR_SEC > 0 )) \
        && (( RECORD_VIDEO_DUR_SEC + PARTIAL_TOLERANCE_SEC < span_sec )); then
        local gap_sec=$(( span_sec - RECORD_VIDEO_DUR_SEC ))
        local vid_fmt gap_fmt
        vid_fmt="$(format_duration "$RECORD_VIDEO_DUR_SEC")"
        gap_fmt="$(format_duration "$gap_sec")"
        RECORD_IS_PARTIAL="true"
        RECORD_PARTIAL_REASON="Video ${vid_fmt} < live chat span ${RECORD_CHAT_SPAN_FMT} (missing ~${gap_fmt})"
        log_warn "⚠️ PARTIAL DETECTED: ${RECORD_PARTIAL_REASON}"
        return 0
    fi

    if (( span_sec > 0 )); then
        log_ok "Completeness check OK: video $(format_duration "$RECORD_VIDEO_DUR_SEC") vs chat span ${RECORD_CHAT_SPAN_FMT} (${msg_count} msgs)"
    fi
    return 1
}

# Zero-delay VOD capture racing against quick stream privating.
grab_vod_fast() {
    local video_url="$1"
    local output_file="$2"
    local min_bytes="${VOD_MIN_BYTES:-5000000}"
    VOD_GRAB_METHOD=""

    if ! command -v yt-dlp >/dev/null 2>&1; then
        log_warn "VOD backup: yt-dlp not installed"
        return 1
    fi

    local -a cookie_args=()
    if [[ "${PUBLIC_STREAM_ONLY:-false}" != "true" ]] \
        && [[ "${COOKIE_STATUS:-}" == "valid" || "${COOKIE_STATUS:-}" == "valid_unverified" ]] \
        && [[ -s "${COOKIES_FILE:-cookies.txt}" ]]; then
        cookie_args=(--cookies "${COOKIES_FILE:-cookies.txt}")
    fi

    # Put proven authenticated clients FIRST when cookies exist, then fast cookieless.
    local -a attempts=()
    if (( ${#cookie_args[@]} > 0 )); then
        attempts+=(
            "cookies|web_creator|Cookies+web_creator"
            "cookies|tv_embedded|Cookies+tv_embedded"
            "cookies|tv_downgraded|Cookies+tv_downgraded"
        )
    fi
    attempts+=(
        "none|android_vr|Android VR (cookieless)"
        "none|mediaconnect|mediaconnect (cookieless)"
        "none|tv_samsung|TV Samsung (cookieless, new default)"
        "none|visionos|visionOS (cookieless, new default)"
        "none|mweb|Mobile Web (cookieless)"
        "none|web|Web (cookieless)"
        "none|ios|iOS (cookieless)"
    )

    local row auth client label sz
    local -a extra=()
    for row in "${attempts[@]}"; do
        IFS='|' read -r auth client label <<< "$row"
        extra=()
        [[ "$auth" == "cookies" ]] && extra=("${cookie_args[@]}")
        rm -f "$output_file"
        log_info "  VOD fast-grab: trying ${label}..."
        if timeout "${VOD_GRAB_TIMEOUT:-1800}" yt-dlp \
            ${extra[@]+"${extra[@]}"} \
            --extractor-args "youtube:player_client=${client}" \
            --socket-timeout 15 \
            --retries 1 \
            --no-part \
            --no-continue \
            --no-check-certificates \
            --no-live-from-start \
            -f "bestvideo[ext=mp4]+bestaudio[ext=m4a]/bestvideo+bestaudio/best" \
            --merge-output-format mp4 \
            -o "$output_file" \
            "$video_url" 2>&1 | tail -5; then
            if [[ -s "$output_file" ]]; then
                sz=$(get_file_size "$output_file")
                if (( sz >= min_bytes )); then
                    VOD_GRAB_METHOD="$label"
                    log_ok "  VOD fast-grab SUCCESS (${label}): $(format_size "$sz")"
                    return 0
                fi
                rm -f "$output_file"
            fi
        fi
    done

    rm -f "$output_file"
    log_warn "  VOD fast-grab: VOD unavailable or already private"
    return 1
}

_ensure_rclone() {
    if command -v rclone >/dev/null 2>&1; then
        return 0
    fi
    log_info "Installing rclone for VOD-only MEGA pool..."
    curl -fsSL https://rclone.org/install.sh | sudo bash >/dev/null 2>&1 || return 1
    command -v rclone >/dev/null 2>&1
}

_update_vod_archive_index() {
    local vid="$1" title="$2" date_str="$3" dur_fmt="$4" dur_sec="$5"
    local size_bytes="$6" size_human="$7" file_link="$8" folder_link="$9" bucket="${10}" method="${11}"

    local existing merged rc attempt max_attempts="${GH_WRITE_MAX_ATTEMPTS:-5}"
    local video_url="https://www.youtube.com/watch?v=${vid}"
    local entry
    entry=$(jq -n \
        --arg vid "$vid" \
        --arg title "$title" \
        --arg date "$date_str" \
        --arg dur_fmt "$dur_fmt" \
        --argjson dur_sec "$dur_sec" \
        --argjson size_bytes "$size_bytes" \
        --arg size_human "$size_human" \
        --arg video_url "$video_url" \
        --arg mega_file_link "$file_link" \
        --arg mega_folder_link "$folder_link" \
        --arg mega_bucket "$bucket" \
        --arg vod_method "$method" \
        --arg saved_at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
        '{
            video_id: $vid,
            title: $title,
            date: $date,
            duration_fmt: $dur_fmt,
            duration_sec: $dur_sec,
            size_bytes: $size_bytes,
            size_human: $size_human,
            video_url: $video_url,
            mega_file_link: $mega_file_link,
            mega_folder_link: $mega_folder_link,
            mega_bucket: $mega_bucket,
            vod_method: $vod_method,
            saved_at: $saved_at
        }')

    # Write local copy so paste updater can read immediately even if GitHub write is offline.
    local local_idx="${VOD_LOCAL_INDEX:-/tmp/vod_mega_archive.json}"
    if [[ -n "${GH_PAT:-}" ]]; then
        for (( attempt=1; attempt<=max_attempts; attempt++ )); do
            existing=$(github_api_read_content "$VOD_ARCHIVE_INDEX" 2>/dev/null) || existing="[]"
            if ! printf '%s' "$existing" | jq -e 'type=="array"' >/dev/null 2>&1; then
                existing="[]"
            fi
            merged=$(printf '%s' "$existing" | jq --argjson e "$entry" \
                '[ $e ] + [ .[] | select(.video_id != $e.video_id) ] | sort_by(.date) | reverse')
            printf '%s' "$merged" > "$local_idx"
            rc=0
            github_api_write "$VOD_ARCHIVE_INDEX" "$merged" "VOD MEGA backup: ${vid} (${date_str})" >/dev/null 2>&1 || rc=$?
            if (( rc == 0 )); then
                log_ok "Updated ${VOD_ARCHIVE_INDEX} with VOD MEGA link"
                return 0
            elif (( rc == 2 )) && (( attempt < max_attempts )); then
                sleep "$attempt"
            else
                log_warn "Could not update ${VOD_ARCHIVE_INDEX} (rc=${rc})"
                return 1
            fi
        done
    else
        printf '[%s]\n' "$entry" > "$local_idx"
    fi
    return 0
}

# Upload VOD ONLY to dedicated VOD MEGA rclone pool + update Rentry & Pastebin.
upload_vod_only_mega() {
    local vod_file="$1"
    local video_id="${2:-${STREAM_VIDEO_ID:-unknown}}"
    local title="${3:-${STREAM_TITLE:-Live Stream VOD}}"

    if [[ ! -s "$vod_file" ]]; then
        log_warn "VOD-only MEGA backup: no VOD file found (${vod_file})"
        return 1
    fi

    if ! _ensure_rclone; then
        log_error "VOD-only MEGA backup: rclone unavailable"
        return 1
    fi

    # Build temporary rclone.conf using VOD_MEGA_ACCOUNTS_JSON -> MEGA_ACCOUNTS_JSON -> accounts.csv
    local accounts_env="${VOD_MEGA_ACCOUNTS_JSON:-${MEGA_ACCOUNTS_JSON:-}}"
    if ! MEGA_ACCOUNTS_JSON="$accounts_env" python3 "$SCRIPT_DIR/mega/generate_rclone_conf.py" \
        --out "$VOD_RCLONE_CONF" \
        --folder "$VOD_MEGA_FOLDER" \
        --union-name "$VOD_RCLONE_UNION" >/dev/null 2>&1; then
        log_warn "VOD-only MEGA backup: no accounts available to build rclone config"
        rm -f "$VOD_RCLONE_CONF"
        return 1
    fi

    local date_str safe_title remote_name up_res state rest bucket
    date_str=$(TZ='Asia/Karachi' date '+%Y-%m-%d')
    safe_title=$(sanitize_filename "$title")
    remote_name="VOD_${date_str}_${video_id}_${safe_title}.mp4"

    log_step "Uploading VOD ONLY to dedicated MEGA pool (${VOD_MEGA_FOLDER}/${remote_name})..."
    if ! up_res=$(RCLONE_CONF="$VOD_RCLONE_CONF" RCLONE_UNION="$VOD_RCLONE_UNION" \
        RCLONE_MEGA_FOLDER="$VOD_MEGA_FOLDER" MEGA_AUTO_PROVISION="${MEGA_AUTO_PROVISION:-true}" \
        bash "$SCRIPT_DIR/rclone-mega-pool.sh" upload "$vod_file" "$remote_name"); then
        log_error "VOD-only MEGA backup: upload failed across pool"
        rm -f "$VOD_RCLONE_CONF"
        return 1
    fi

    state="${up_res%%|*}"
    rest="${up_res#*|}"
    bucket="${rest%%|*}"

    local folder_clean="${VOD_MEGA_FOLDER#/}"
    local file_link="" folder_link=""
    if [[ "$state" == "UPLOADED" || "$state" == "EXISTS" ]]; then
        file_link=$(rclone --config "$VOD_RCLONE_CONF" link "${bucket}:${folder_clean}/${remote_name}" 2>/dev/null \
            | grep -oE 'https://mega\.nz/[^[:space:]]+' | head -1 || true)
        folder_link=$(RCLONE_CONF="$VOD_RCLONE_CONF" RCLONE_MEGA_FOLDER="$VOD_MEGA_FOLDER" \
            bash "$SCRIPT_DIR/rclone-mega-pool.sh" link "$bucket" || true)
    fi
    rm -f "$VOD_RCLONE_CONF"

    local vod_dur vod_dur_fmt vod_bytes vod_human
    vod_dur=$(_video_duration_sec "$vod_file")
    vod_dur_fmt="$(format_duration "$vod_dur")"
    vod_bytes=$(get_file_size "$vod_file")
    vod_human="$(format_size "$vod_bytes")"

    set_env "VOD_MEGA_FILE_LINK"   "$file_link"
    set_env "VOD_MEGA_FOLDER_LINK" "$folder_link"
    set_env "VOD_MEGA_BUCKET"      "$bucket"
    set_env "VOD_MEGA_SIZE_HUMAN"  "$vod_human"
    set_env "VOD_MEGA_DURATION"    "$vod_dur_fmt"

    log_ok "VOD-only MEGA backup OK: bucket=${bucket} file=${file_link:-unavailable} folder=${folder_link:-unavailable}"

    _update_vod_archive_index "$video_id" "$title" "$date_str" "$vod_dur_fmt" "$vod_dur" \
        "$vod_bytes" "$vod_human" "$file_link" "$folder_link" "$bucket" "${VOD_GRAB_METHOD:-yt-dlp}" || true

    # Publish VOD-only catalog to Rentry & Pastebin
    if [[ -f "$SCRIPT_DIR/format_vod_pastes.py" ]]; then
        local paste_out rentry_url pastebin_url
        paste_out=$(VOD_LOCAL_INDEX="${VOD_LOCAL_INDEX:-/tmp/vod_mega_archive.json}" \
            python3 "$SCRIPT_DIR/format_vod_pastes.py" 2>&1 || true)
        echo "$paste_out"
        rentry_url=$(printf '%s\n' "$paste_out" | grep -oE 'https://rentry\.co/[^[:space:]]+' | head -1 || true)
        pastebin_url=$(printf '%s\n' "$paste_out" | grep -oE 'https://pastebin\.com/[^[:space:]]+' | head -1 || true)
        [[ -n "$rentry_url" ]] && set_env "VOD_RENTRY_URL" "$rentry_url"
        [[ -n "$pastebin_url" ]] && set_env "VOD_PASTEBIN_URL" "$pastebin_url"
    fi

    # Remove local VOD backup file so disk stays clean
    rm -f "$vod_file"
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    cmd="${1:-backup}"
    shift || true
    case "$cmd" in
        chat-span)    chat_span_stats "${1:-}" "${2:-}" ;;
        check-partial) check_partial_against_chat "${1:?video file required}" "${2:-}" "${3:-}" ;;
        grab)         grab_vod_fast "${1:?url required}" "${2:?out file required}" ;;
        upload)       upload_vod_only_mega "${1:?vod file required}" "${2:-}" "${3:-}" ;;
        backup)
            vod_tmp="${VOD_BACKUP_FILE:-/tmp/stream-recorder/vod_only_backup.mp4}"
            vid="${STREAM_VIDEO_ID:-}"
            title="${STREAM_TITLE:-Live Stream VOD}"
            url="${STREAM_URL:-https://www.youtube.com/watch?v=${vid}}"
            if [[ ! -s "$vod_tmp" ]]; then
                # Fast retry (no 60s sleep): streamer privates within seconds.
                for try in 1 2 3; do
                    grab_vod_fast "$url" "$vod_tmp" && break
                    (( try < 3 )) && sleep 5
                done
            fi
            if [[ -s "$vod_tmp" ]]; then
                upload_vod_only_mega "$vod_tmp" "$vid" "$title"
            else
                log_warn "VOD backup: no VOD available for ${vid} (likely already private)"
                exit 0
            fi
            ;;
        *)
            echo "Usage: $0 {chat-span|check-partial|grab|upload|backup}" >&2
            exit 2
            ;;
    esac
fi
