#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  VOD-ONLY MEGA BACKUP & CHAT-SPAN PARTIAL DETECTOR                           ║
# ║  1. Compares recorded video duration against live chat span (max(t)-min(t)). ║
# ║  2. Flags shorter captures as RECORD_IS_PARTIAL=true for Discord ⚠️ PARTIAL. ║
# ║  3. Captures the REAL YouTube VOD in parallel WHILE still live/public       ║
# ║     (--live-from-start from recording start), because post-stream grabbing  ║
# ║     loses to instant privating; post-stream grab stays as second chance.    ║
# ║     Never a copy of the live recording.                                     ║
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

# Client cascade shared by both VOD paths: proven authenticated clients
# FIRST when cookies exist, then cookieless. $1 = "cookies" if cookie args
# are available, anything else for cookieless only.
_vod_attempt_rows() {
    if [[ "${1:-}" == "cookies" ]]; then
        printf '%s\n' \
            "cookies|web_creator|Cookies+web_creator" \
            "cookies|tv_embedded|Cookies+tv_embedded" \
            "cookies|tv_downgraded|Cookies+tv_downgraded"
    fi
    printf '%s\n' \
        "none|android_vr|Android VR (cookieless)" \
        "none|mediaconnect|mediaconnect (cookieless)" \
        "none|tv_samsung|TV Samsung (cookieless, new default)" \
        "none|visionos|visionOS (cookieless, new default)" \
        "none|mweb|Mobile Web (cookieless)" \
        "none|web|Web (cookieless)" \
        "none|ios|iOS (cookieless)"
}

# A VOD file counts only when it is big enough and (when ffprobe exists)
# has a real duration — a 0-byte or header-only merge is not a backup.
vod_file_valid() {
    local file="$1"
    local min_bytes="${VOD_MIN_BYTES:-5000000}"
    [[ -s "$file" ]] || return 1
    local sz
    sz=$(get_file_size "$file")
    (( sz >= min_bytes )) || return 1
    if command -v ffprobe >/dev/null 2>&1; then
        local dur
        dur=$(_video_duration_sec "$file")
        (( dur > 0 )) || return 1
    fi
    return 0
}

# Salvage separate audio/video tracks a failed yt-dlp merge left behind
# (e.g. the stream went private mid-merge). $1 = intended output file;
# tracks are searched next to it as <base>.live<N>.* and <base>.* .
# Never touches the main live recording — only VOD-capture tracks.
salvage_vod_tracks() {
    local output_file="$1"
    vod_file_valid "$output_file" && return 0
    command -v ffmpeg >/dev/null 2>&1 || return 1
    command -v ffprobe >/dev/null 2>&1 || return 1

    local base="${output_file%.mp4}"
    local vid_f="" aud_f="" f kinds
    for f in "${base}".live* "${base}".f*; do
        [[ -f "$f" && -s "$f" && "$f" != "$output_file" ]] || continue
        kinds=$(ffprobe -v error -show_entries stream=codec_type -of csv=p=0 "$f" 2>/dev/null | sort -u | tr '\n' ' ')
        if [[ "$kinds" == *"video"* && "$kinds" == *"audio"* ]]; then
            # Already-muxed track: it IS a valid VOD if big/long enough.
            if vod_file_valid "$f"; then
                cp -f "$f" "$output_file"
                log_ok "  VOD salvage: muxed track $(basename "$f") promoted to VOD backup"
                return 0
            fi
        elif [[ "$kinds" == *"video"* ]]; then
            [[ -z "$vid_f" || $(get_file_size "$f") -gt $(get_file_size "$vid_f") ]] && vid_f="$f"
        elif [[ "$kinds" == *"audio"* ]]; then
            [[ -z "$aud_f" || $(get_file_size "$f") -gt $(get_file_size "$aud_f") ]] && aud_f="$f"
        fi
    done

    [[ -n "$vid_f" ]] || return 1
    local tmp_out="${base}.salvage.mp4"
    rm -f "$tmp_out"
    if [[ -n "$aud_f" ]]; then
        ffmpeg -y -v error -i "$vid_f" -i "$aud_f" -c copy -movflags +faststart "$tmp_out" 2>/dev/null || true
    else
        ffmpeg -y -v error -i "$vid_f" -c copy -movflags +faststart "$tmp_out" 2>/dev/null || true
    fi
    if vod_file_valid "$tmp_out"; then
        mv -f "$tmp_out" "$output_file"
        log_ok "  VOD salvage: merged leftover tracks into VOD backup ($(format_size "$(get_file_size "$output_file")"))"
        return 0
    fi
    rm -f "$tmp_out"
    return 1
}

# Completeness verdict for a captured real VOD: echoes ok|partial|invalid.
# ok = valid size, both audio+video streams, and duration within tolerance
# of the expected stream/chat span when one is known ($2, seconds).
vod_completeness() {
    local file="$1"
    local expected_sec="${2:-0}"
    vod_file_valid "$file" || { echo invalid; return 0; }
    if command -v ffprobe >/dev/null 2>&1; then
        local kinds
        kinds=$(ffprobe -v error -show_entries stream=codec_type -of csv=p=0 "$file" 2>/dev/null | sort -u | tr '\n' ' ')
        if [[ "$kinds" != *"video"* || "$kinds" != *"audio"* ]]; then
            echo partial; return 0
        fi
        if [[ "$expected_sec" =~ ^[0-9]+$ ]] && (( expected_sec > 0 )); then
            local dur
            dur=$(_video_duration_sec "$file")
            if (( dur + ${PARTIAL_TOLERANCE_SEC:-120} < expected_sec )); then
                echo partial; return 0
            fi
        fi
    fi
    echo ok
}

# Total downloaded bytes for one race attempt (merged file + its tracks).
_vod_attempt_bytes() {
    local attempt_file="$1"
    local base="${attempt_file%.mp4}"
    local total=0 f
    for f in "$attempt_file" "${base}".f* "${base}".part; do
        [[ -f "$f" ]] && total=$((total + $(get_file_size "$f")))
    done
    echo "$total"
}

# REAL VOD capture WHILE the stream is still live/public (2026-12-26).
# Post-stream grabbing loses the race: the streamer privates within
# seconds of ending, so a grab launched at stream end is already too
# late. This runs in the background from the second live is detected,
# downloading YouTube's own VOD from the beginning and following it
# live; when the stream ends the file is already here. Several proven
# clients race in parallel, first healthy progress wins and losers are
# killed, so one bot-walled/slow client cannot waste the live window.
# If the winner dies mid-live, another race round continues while the
# stream is still public. Real VOD only, never a recording copy.
grab_vod_live_from_start() {
    local video_url="$1"
    local output_file="$2"
    VOD_GRAB_METHOD=""

    if ! command -v yt-dlp >/dev/null 2>&1; then
        log_warn "VOD live capture: yt-dlp not installed"
        return 1
    fi

    local -a cookie_args=()
    if [[ "${PUBLIC_STREAM_ONLY:-false}" != "true" ]] \
        && [[ "${COOKIE_STATUS:-}" == "valid" || "${COOKIE_STATUS:-}" == "valid_unverified" ]] \
        && [[ -s "${COOKIES_FILE:-cookies.txt}" ]]; then
        cookie_args=(--cookies "${COOKIES_FILE:-cookies.txt}")
    fi
    local cookie_mode="none"
    (( ${#cookie_args[@]} > 0 )) && cookie_mode="cookies"

    local -a rows=()
    mapfile -t rows < <(_vod_attempt_rows "$cookie_mode")
    local base="${output_file%.mp4}"
    local race_n="${VOD_RACE_CLIENTS:-3}"
    local rounds="${VOD_RACE_ROUNDS:-3}"
    local poll_sec="${VOD_RACE_POLL_SEC:-5}"
    local decide_sec="${VOD_RACE_DECIDE_SEC:-180}"
    local win_bytes="${VOD_RACE_WIN_BYTES:-5000000}"

    local round start_idx i row auth client label
    for (( round=1; round<=rounds; round++ )); do
        start_idx=$((round - 1))
        local -a pids=() labels=() files=() prev_bytes=()
        for (( i=0; i<race_n; i++ )); do
            local ridx=$((start_idx + i))
            (( ridx < ${#rows[@]} )) || break
            row="${rows[$ridx]}"
            IFS='|' read -r auth client label <<< "$row"
            local -a extra=()
            [[ "$auth" == "cookies" ]] && extra=("${cookie_args[@]}")
            local attempt_file="${base}.live$((ridx + 1)).mp4"
            log_info "  VOD race round ${round}: launching ${label} (live-from-start, real VOD)..."
            # Bounded fragments so the race never starves main recording/chat.
            setsid timeout "${VOD_LIVE_TIMEOUT:-23400}" yt-dlp \
                ${extra[@]+"${extra[@]}"} \
                --extractor-args "youtube:player_client=${client}" \
                --socket-timeout 30 \
                --retries 10 \
                --fragment-retries 10 \
                --no-check-certificates \
                --live-from-start \
                --concurrent-fragments "${VOD_CONCURRENT_FRAGMENTS:-2}" \
                --fixup never \
                -f "bestvideo[ext=mp4]+bestaudio[ext=m4a]/bestvideo+bestaudio/best" \
                --merge-output-format mp4 \
                -o "$attempt_file" \
                "$video_url" >/dev/null 2>&1 &
            pids+=($!)
            labels+=("$label")
            files+=("$attempt_file")
            prev_bytes+=(0)
        done
        (( ${#pids[@]} > 0 )) || break

        # First healthy progress wins: bytes past the threshold and growing,
        # or a finished valid file. Decide fast, kill losers immediately.
        local winner=-1 waited=0 alive=0 bytes
        while (( waited < decide_sec )); do
            sleep "$poll_sec"
            waited=$((waited + poll_sec))
            alive=0
            for (( i=0; i<${#pids[@]}; i++ )); do
                if kill -0 "${pids[$i]}" 2>/dev/null; then
                    alive=$((alive + 1))
                    bytes=$(_vod_attempt_bytes "${files[$i]}")
                    if (( bytes >= win_bytes && bytes > prev_bytes[i] )); then
                        winner=$i
                        break
                    fi
                    prev_bytes[i]=$bytes
                elif vod_file_valid "${files[$i]}"; then
                    winner=$i
                    break
                fi
            done
            (( winner >= 0 )) && break
            (( alive == 0 )) && break
        done

        if (( winner < 0 )); then
            # Nobody crossed the threshold in time: keep the furthest-along
            # live attempt, kill the rest. All-zero means all bot-walled.
            local best_bytes=0
            for (( i=0; i<${#pids[@]}; i++ )); do
                kill -0 "${pids[$i]}" 2>/dev/null || continue
                bytes=$(_vod_attempt_bytes "${files[$i]}")
                if (( bytes > best_bytes )); then
                    best_bytes=$bytes
                    winner=$i
                fi
            done
        fi

        if (( winner < 0 )); then
            for (( i=0; i<${#pids[@]}; i++ )); do
                kill -TERM -- "-${pids[$i]}" 2>/dev/null || kill -TERM "${pids[$i]}" 2>/dev/null || true
            done
            for (( i=0; i<${#pids[@]}; i++ )); do wait "${pids[$i]}" 2>/dev/null || true; done
            if salvage_vod_tracks "$output_file"; then
                VOD_GRAB_METHOD="live-from-start race round ${round} (salvaged tracks)"
                return 0
            fi
            log_warn "  VOD race round ${round}: no client made progress, next round"
            continue
        fi

        log_ok "  VOD race winner: ${labels[$winner]} (round ${round}); killing losers"
        for (( i=0; i<${#pids[@]}; i++ )); do
            (( i == winner )) && continue
            kill -TERM -- "-${pids[$i]}" 2>/dev/null || kill -TERM "${pids[$i]}" 2>/dev/null || true
        done
        for (( i=0; i<${#pids[@]}; i++ )); do
            (( i == winner )) && continue
            wait "${pids[$i]}" 2>/dev/null || true
        done

        wait "${pids[$winner]}" 2>/dev/null || true
        if vod_file_valid "${files[$winner]}"; then
            mv -f "${files[$winner]}" "$output_file"
            VOD_GRAB_METHOD="live-from-start ${labels[$winner]}"
            log_ok "  VOD live-from-start SUCCESS (${labels[$winner]}): $(format_size "$(get_file_size "$output_file")"), completeness=$(vod_completeness "$output_file" "${RECORD_CHAT_SPAN_SEC:-0}")"
            return 0
        fi
        if salvage_vod_tracks "$output_file"; then
            VOD_GRAB_METHOD="live-from-start ${labels[$winner]} (salvaged tracks)"
            return 0
        fi
        log_warn "  VOD race winner ${labels[$winner]} died without a valid VOD; continuation round while still public"
    done

    log_warn "  VOD live-from-start capture failed (post-stream grab remains as second chance)"
    return 1
}

# Zero-delay VOD capture racing against quick stream privating.
# Second chance only: the parallel live-from-start capture above is the
# primary real-VOD path, this post-stream grab runs if that missed.
# VOD_GRAB_TIMEOUT (default 1800) is the TOTAL deadline across ALL client
# attempts in one call, not per attempt: each attempt gets only the
# remaining seconds, so slow rows cannot stack hours and delay the
# VOD-as-main verdict/uploads. A caller may set VOD_GRAB_DEADLINE_EPOCH
# to bound several calls together (backup mode does); the earlier of the
# two deadlines wins.
grab_vod_fast() {
    local video_url="$1"
    local output_file="$2"
    local min_bytes="${VOD_MIN_BYTES:-5000000}"
    VOD_GRAB_METHOD=""

    local total_timeout="${VOD_GRAB_TIMEOUT:-1800}"
    [[ "$total_timeout" =~ ^[0-9]+$ ]] && (( total_timeout > 0 )) || total_timeout=1800
    local deadline=$(( $(date +%s) + total_timeout ))
    if [[ "${VOD_GRAB_DEADLINE_EPOCH:-}" =~ ^[0-9]+$ ]] \
        && (( VOD_GRAB_DEADLINE_EPOCH < deadline )); then
        deadline="$VOD_GRAB_DEADLINE_EPOCH"
    fi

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

    local cookie_mode="none"
    (( ${#cookie_args[@]} > 0 )) && cookie_mode="cookies"

    local row auth client label sz remaining
    local -a extra=()
    while IFS='|' read -r auth client label; do
        [[ -n "$client" ]] || continue
        remaining=$(( deadline - $(date +%s) ))
        if (( remaining <= 0 )); then
            log_warn "  VOD fast-grab: total timeout ${total_timeout}s reached; skipping remaining clients"
            break
        fi
        extra=()
        [[ "$auth" == "cookies" ]] && extra=("${cookie_args[@]}")
        rm -f "$output_file"
        log_info "  VOD fast-grab: trying ${label} (${remaining}s left of ${total_timeout}s total)..."
        if timeout "$remaining" yt-dlp \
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
    done < <(_vod_attempt_rows "$cookie_mode")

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

# Print "<email>\t<password>" for pool bucket megaN (accounts in the same
# order generate_rclone_conf.py numbers them). Caller captures into vars;
# credentials must never be logged.
_vod_pool_account_creds() {
    local bucket="$1" idx="${1#mega}"
    [[ "$idx" =~ ^[0-9]+$ ]] || return 1
    MEGA_ACCOUNTS_JSON="${VOD_MEGA_ACCOUNTS_JSON:-${MEGA_ACCOUNTS_JSON:-}}" \
    python3 - "$idx" "$SCRIPT_DIR/mega/accounts.csv" <<'PY'
import csv, json, os, sys
from pathlib import Path
idx = int(sys.argv[1]) - 1
accounts = []
raw = os.environ.get("MEGA_ACCOUNTS_JSON", "").strip()
if raw:
    data = json.loads(raw)
    items = data.get("accounts", data) if isinstance(data, dict) else data
    for item in items if isinstance(items, list) else []:
        if isinstance(item, dict):
            email = str(item.get("email") or item.get("Email") or "").strip()
            pwd = str(item.get("password") or item.get("mega_password")
                      or item.get("MEGA Password") or "").strip()
            if email and pwd:
                accounts.append((email, pwd))
else:
    p = Path(sys.argv[2])
    if p.is_file():
        with p.open(encoding="utf-8", newline="") as fh:
            reader = csv.reader(fh)
            next(reader, None)
            for row in reader:
                if len(row) >= 2:
                    email = row[0].strip().strip('"')
                    pwd = row[1].strip().strip('"')
                    if email and pwd and "@" in email:
                        accounts.append((email, pwd))
seen, uniq = set(), []
for email, pwd in accounts:
    if email.lower() not in seen:
        seen.add(email.lower())
        uniq.append((email, pwd))
if 0 <= idx < len(uniq):
    print(f"{uniq[idx][0]}\t{uniq[idx][1]}")
else:
    sys.exit(1)
PY
}

# Capture a public MEGA link for /<folder>/<name> in pool bucket megaN.
# rclone's mega backend link often returns empty (2026-12-27: upload OK,
# links empty), so fall back to MEGAcmd mega-export -a, the same path the
# main recording upload uses successfully. Errors are logged, not hidden.
_vod_capture_mega_link() {
    local bucket="$1" remote_path="$2" link="" err=""
    local folder_clean="${VOD_MEGA_FOLDER#/}"
    local try
    for try in 1 2 3; do
        err=$(rclone --config "$VOD_RCLONE_CONF" link "${bucket}:${folder_clean}/${remote_path}" 2>&1 >/dev/null) || true
        link=$(rclone --config "$VOD_RCLONE_CONF" link "${bucket}:${folder_clean}/${remote_path}" 2>/dev/null \
            | grep -oE 'https://mega\.nz/[^[:space:])]+' | head -1 || true)
        [[ -n "$link" ]] && { printf '%s' "$link"; return 0; }
        (( try < 3 )) && sleep 5
    done
    log_warn "VOD MEGA link: rclone link empty for ${remote_path} (${err:0:160}); trying MEGAcmd export" >&2
    if command -v mega-export >/dev/null 2>&1 && command -v mega-login >/dev/null 2>&1; then
        local creds email pass exp_out
        creds=$(_vod_pool_account_creds "$bucket") || creds=""
        email="${creds%%$'\t'*}"
        pass="${creds#*$'\t'}"
        if [[ -n "$email" && -n "$pass" && "$email" != "$pass" ]]; then
            mega-logout >/dev/null 2>&1 || true
            if mega-login "$email" "$pass" >/dev/null 2>&1; then
                exp_out=$(mega-export -a "/${folder_clean}/${remote_path}" 2>&1) || true
                link=$(printf '%s' "$exp_out" | grep -oE 'https://mega\.nz/[^[:space:])]+' | head -1 || true)
                if [[ -z "$link" ]]; then
                    # Already exported (rclone link may create it but return
                    # empty): plain mega-export prints the existing link.
                    exp_out=$(mega-export "/${folder_clean}/${remote_path}" 2>&1) || true
                    link=$(printf '%s' "$exp_out" | grep -oE 'https://mega\.nz/[^[:space:])]+' | head -1 || true)
                fi
                mega-logout >/dev/null 2>&1 || true
                [[ -n "$link" ]] && { printf '%s' "$link"; return 0; }
                log_warn "VOD MEGA link: mega-export gave no link for ${remote_path}: ${exp_out:0:300}" >&2
            else
                log_warn "VOD MEGA link: MEGAcmd login failed for bucket ${bucket}" >&2
            fi
        else
            log_warn "VOD MEGA link: no pool credentials found for bucket ${bucket}" >&2
        fi
    else
        log_warn "VOD MEGA link: MEGAcmd not available for export fallback" >&2
    fi
    return 1
}

_build_vod_rclone_conf() {
    local accounts_env="${VOD_MEGA_ACCOUNTS_JSON:-${MEGA_ACCOUNTS_JSON:-}}"
    MEGA_ACCOUNTS_JSON="$accounts_env" python3 "$SCRIPT_DIR/mega/generate_rclone_conf.py" \
        --out "$VOD_RCLONE_CONF" \
        --folder "$VOD_MEGA_FOLDER" \
        --union-name "$VOD_RCLONE_UNION" >/dev/null 2>&1
}

# Backfill empty mega links in the VOD archive index from files already in
# the MEGA pool (matched by video_id in the remote filename).
backfill_vod_mega_links() {
    _ensure_rclone || { log_error "VOD link backfill: rclone unavailable"; return 1; }
    _build_vod_rclone_conf || { log_warn "VOD link backfill: no accounts for rclone config"; return 1; }
    local folder_clean="${VOD_MEGA_FOLDER#/}"
    local entries vid bucket remote_name file_link folder_link updated=0
    entries=$(python3 - "$VOD_ARCHIVE_INDEX" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
data = json.loads(p.read_text(encoding="utf-8")) if p.is_file() else []
for e in data if isinstance(data, list) else []:
    link = e.get("mega_file_link") or ""
    if not link or link.endswith(")") or e.get("mega_folder_link") == link:
        print(f"{e.get('video_id','')}\t{e.get('mega_bucket') or 'mega1'}")
PY
)
    while IFS=$'\t' read -r vid bucket; do
        [[ -n "$vid" ]] || continue
        remote_name=$(rclone --config "$VOD_RCLONE_CONF" lsf "${bucket}:${folder_clean}" --files-only 2>/dev/null \
            | grep -F "$vid" | head -1 || true)
        if [[ -z "$remote_name" ]]; then
            log_warn "VOD link backfill: no remote file matching ${vid} in ${bucket}:${folder_clean}"
            continue
        fi
        file_link=$(_vod_capture_mega_link "$bucket" "$remote_name") || file_link=""
        folder_link=$(_vod_capture_mega_link "$bucket" "") || folder_link=""
        if [[ -n "$file_link" ]]; then
            python3 - "$VOD_ARCHIVE_INDEX" "$vid" "$file_link" "$folder_link" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
data = json.loads(p.read_text(encoding="utf-8"))
for e in data:
    if e.get("video_id") == sys.argv[2]:
        e["mega_file_link"] = sys.argv[3]
        e["mega_folder_link"] = sys.argv[4] if sys.argv[4] and sys.argv[4] != sys.argv[3] else ""
p.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
PY
            log_ok "VOD link backfill: ${vid} -> ${file_link}"
            updated=$((updated + 1))
        else
            log_warn "VOD link backfill: could not capture link for ${vid}"
        fi
    done <<< "$entries"
    rm -f "$VOD_RCLONE_CONF"
    if [[ -f "$SCRIPT_DIR/format_vod_pastes.py" ]]; then
        VOD_LOCAL_INDEX="$VOD_ARCHIVE_INDEX" python3 "$SCRIPT_DIR/format_vod_pastes.py" || true
    fi
    log_ok "VOD link backfill done: ${updated} link(s) captured"
    [[ "$updated" -gt 0 ]]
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
    if ! _build_vod_rclone_conf; then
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

    local file_link="" folder_link=""
    if [[ "$state" == "UPLOADED" || "$state" == "EXISTS" ]]; then
        file_link=$(_vod_capture_mega_link "$bucket" "$remote_name") || file_link=""
        folder_link=$(_vod_capture_mega_link "$bucket" "") || folder_link=""
        [[ "$folder_link" == "$file_link" ]] && folder_link=""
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
        grab-live)    grab_vod_live_from_start "${1:?url required}" "${2:?out file required}" ;;
        upload)       upload_vod_only_mega "${1:?vod file required}" "${2:-}" "${3:-}" ;;
        link-backfill) backfill_vod_mega_links ;;
        backup)
            # One shared deadline for every grab below (3 retries + the
            # partial-VOD alt grab), so backup mode as a whole stays
            # within VOD_GRAB_TIMEOUT instead of multiplying it per call.
            _vod_grab_total="${VOD_GRAB_TIMEOUT:-1800}"
            [[ "$_vod_grab_total" =~ ^[0-9]+$ ]] && (( _vod_grab_total > 0 )) || _vod_grab_total=1800
            VOD_GRAB_DEADLINE_EPOCH=$(( $(date +%s) + _vod_grab_total ))
            export VOD_GRAB_DEADLINE_EPOCH
            vod_tmp="${VOD_BACKUP_FILE:-/tmp/stream-recorder/vod_only_backup.mp4}"
            vid="${STREAM_VIDEO_ID:-}"
            title="${STREAM_TITLE:-Live Stream VOD}"
            url="${STREAM_URL:-https://www.youtube.com/watch?v=${vid}}"
            # Parallel live-from-start capture may have left salvageable
            # tracks if its merge died at privating; rescue those first.
            vod_file_valid "$vod_tmp" || salvage_vod_tracks "$vod_tmp" || true
            if ! vod_file_valid "$vod_tmp"; then
                # Fast retry (no 60s sleep): streamer privates within seconds.
                for try in 1 2 3; do
                    grab_vod_fast "$url" "$vod_tmp" && break
                    (( try < 3 )) && sleep 5
                done
            fi
            if vod_file_valid "$vod_tmp"; then
                # Completeness gate before MEGA upload: both streams and
                # duration vs chat span. If partial, one post-stream grab
                # attempt for a longer real VOD; keep whichever is longer,
                # upload the best real VOD either way (never discard).
                verdict=$(vod_completeness "$vod_tmp" "${RECORD_CHAT_SPAN_SEC:-0}")
                log_info "VOD completeness before MEGA upload: ${verdict} (duration $(_video_duration_sec "$vod_tmp")s, chat span ${RECORD_CHAT_SPAN_SEC:-0}s, $(format_size "$(get_file_size "$vod_tmp")"))"
                if [[ "$verdict" == "partial" ]]; then
                    vod_alt="${vod_tmp%.mp4}.postgrab.mp4"
                    if grab_vod_fast "$url" "$vod_alt" && vod_file_valid "$vod_alt" \
                        && (( $(_video_duration_sec "$vod_alt") > $(_video_duration_sec "$vod_tmp") )); then
                        mv -f "$vod_alt" "$vod_tmp"
                        log_ok "Post-stream grab produced a longer real VOD; using it for MEGA collection"
                    else
                        rm -f "$vod_alt"
                        log_warn "VOD is partial and post-stream grab could not beat it; uploading best real VOD anyway"
                    fi
                fi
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
