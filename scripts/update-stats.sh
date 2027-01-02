#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  STREAM RECORDER, PERSISTENT STATISTICS ENGINE                               ║
# ║  Tracks lifetime recording statistics in stats.json via GitHub API.          ║
# ║  Every recording updates: total_streams, total_hours, total_gb, averages.    ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/utils.sh"

# ═══════════════════════════════════════════════════════════════════════════════
#  UPDATE STATISTICS
# ═══════════════════════════════════════════════════════════════════════════════

update_stats() {
    log_header "UPDATING STATISTICS"
    
    local duration_sec="${RECORD_DURATION_SEC:-0}"
    local size_bytes="${RECORD_SIZE_BYTES:-0}"
    local stream_title="${STREAM_TITLE:-Unknown Stream}"
    local stream_channel="${STREAM_CHANNEL:-Unknown Channel}"
    local current_date
    current_date=$(now_pkt)
    
    local duration_hours
    duration_hours=$(echo "scale=4; $duration_sec / 3600" | bc)
    [[ "$duration_hours" == .* ]] && duration_hours="0${duration_hours}"
    local size_gb
    size_gb=$(echo "scale=4; $size_bytes / 1073741824" | bc)
    [[ "$size_gb" == .* ]] && size_gb="0${size_gb}"
    
    log_info "New recording data:"
    log_info "  Duration : $(format_duration "$duration_sec") (${duration_hours}h)"
    log_info "  Size     : $(format_size "$size_bytes") (${size_gb} GB)"
    log_info "  Title    : ${stream_title}"
    
    # ── RECOMPUTE FROM TRUTH (see block below) ───────────────────────────────
    log_step "Recomputing totals from data/recordings.json..."
    # The old incremental += drifted permanently (observed: stats claimed
    # 10.09 GB while recordings.json summed to 5.6 GB). Totals are now always
    # derived from data/recordings.json — the canonical index — so every
    # writer path (recorder, importer, reconciler, repairs) stays consistent
    # and past drift self-heals on the next recording.
    local rec_json total_streams=0 total_hours=0 total_gb=0 avg_duration=0
    rec_json=$(github_api_read_content "data/recordings.json" 2>/dev/null) || {
        log_error "recordings.json unreadable — refusing to publish zeroed stats"
        return 1
    }
    if ! echo "$rec_json" | jq -e 'type=="array"' >/dev/null 2>&1; then
        log_error "recordings.json is not an array — refusing to publish zeroed stats"
        return 1
    fi

    # Include the CURRENT capture even if its gallery entry isn't written yet
    local current_entry='null'
    if [[ "${QUARANTINE_DECISION:-allow}" != "quarantine" && -n "${STREAM_VIDEO_ID:-}" ]]; then
        current_entry=$(jq -n --arg id "${STREAM_VIDEO_ID}" \
            --argjson dur "${duration_sec:-0}" --argjson size "${size_bytes:-0}" \
            '{video_id:$id, duration_sec:$dur, size_bytes:$size}')
    fi

    read -r total_streams total_seconds total_bytes < <(
        echo "$rec_json" | jq -r --argjson cur "$current_entry" '
        ( . + [$cur] | map(select(. != null))
          | map(select((.fromYouTube // false) != true and (.isShort // false) != true))
          | unique_by(.video_id)
          | {
              n: length,
              secs: ([.[].duration_sec // 0 | tonumber? // 0] | add // 0),
              bytes: ([.[].size_bytes // 0 | tonumber? // 0] | add // 0)
            } )
        | "\(.n) \(.secs) \(.bytes)"' 2>/dev/null || echo "0 0 0"
    )
    total_streams=${total_streams:-0}
    total_seconds=${total_seconds:-0}
    total_bytes=${total_bytes:-0}

    total_hours=$(echo "scale=2; $total_seconds / 3600" | bc)
    total_gb=$(echo "scale=2; $total_bytes / 1073741824" | bc)
    (( total_streams > 0 )) && avg_duration=$(echo "scale=2; $total_hours / $total_streams" | bc) || avg_duration=0
    [[ "$total_hours"  == .* ]] && total_hours="0${total_hours}"
    [[ "$total_gb"     == .* ]] && total_gb="0${total_gb}"
    [[ "$avg_duration" == .* ]] && avg_duration="0${avg_duration}"

    # Per-provider counts also recomputed from the index (non-empty link = hit)
    local src_archive=0 src_mega=0 src_pixel=0 src_gofile=0 src_st0807=0 src_viking=0
    read -r src_archive src_mega src_pixel src_gofile src_st0807 src_viking < <(
        echo "$rec_json" | jq -r '
        def nonempty($k): ([.[] | select((.[$k] // "") != "")] | length);
        "\(nonempty("archive_link")) \(nonempty("mega_link")) \(nonempty("pixeldrain_link")) \(nonempty("gofile_link")) \(nonempty("st0807_link")) \(nonempty("vikingfile_link"))"' 2>/dev/null || echo "0 0 0 0 0 0"
    )

    log_info "Recomputed from recordings.json: ${total_streams} streams, ${total_hours}h, ${total_gb} GB, avg ${avg_duration}h"
    log_info "Sources: archive=${src_archive}, mega=${src_mega}, pixel=${src_pixel}, gofile=${src_gofile}, 0807=${src_st0807}, viking=${src_viking}"
    
    # ── Build new stats JSON ─────────────────────────────────────────────────
    local new_stats
    new_stats=$(jq -n \
        --arg total_streams      "$total_streams" \
        --arg total_hours        "$total_hours" \
        --arg total_gb           "$total_gb" \
        --arg avg_duration_hours "$avg_duration" \
        --arg src_archive        "$src_archive" \
        --arg src_mega           "$src_mega" \
        --arg src_pixel          "$src_pixel" \
        --arg src_gofile         "$src_gofile" \
        --arg src_st0807         "$src_st0807" \
        --arg src_viking         "$src_viking" \
        --arg last_title         "$stream_title" \
        --arg last_channel       "$stream_channel" \
        --arg last_date          "$current_date" \
        --arg last_duration      "$(format_duration "$duration_sec")" \
        --arg last_size_gb       "$size_gb" \
        --arg updated_at         "$(now_utc_iso)" \
        '{
            total_streams: ($total_streams | tonumber // 0 | floor),
            total_hours: ($total_hours | tonumber // 0),
            total_gb: ($total_gb | tonumber // 0),
            avg_duration_hours: ($avg_duration_hours | tonumber // 0),
            sources: {
                archive: ($src_archive | tonumber // 0),
                mega: ($src_mega | tonumber // 0),
                pixel: ($src_pixel | tonumber // 0),
                gofile: ($src_gofile | tonumber // 0),
                st0807: ($src_st0807 | tonumber // 0),
                vikingfile: ($src_viking | tonumber // 0)
            },
            last_stream: {
                title: $last_title,
                channel: $last_channel,
                date: $last_date,
                duration: $last_duration,
                size_gb: ($last_size_gb | tonumber // 0)
            },
            updated_at: $updated_at
        }')
    
    # ── Write to GitHub ──────────────────────────────────────────────────────
    log_step "Saving stats.json to GitHub..."
    
    if github_api_write "stats.json" "$new_stats" "Stats update: ${total_streams} streams, ${total_hours}h, ${total_gb} GB"; then
        log_ok "Statistics updated successfully"
    else
        log_error "Failed to update stats.json"
        return 1
    fi
    
    # ── Export for other scripts ─────────────────────────────────────────────
    set_env "LIFETIME_TOTAL_STREAMS" "$total_streams"
    set_env "LIFETIME_TOTAL_HOURS" "$total_hours"
    set_env "LIFETIME_TOTAL_GB" "$total_gb"
    set_env "LIFETIME_AVG_DURATION" "$avg_duration"
    
    log_separator
    log_ok "═══ STATISTICS SUMMARY ═══"
    log_info "  Total Streams : ${total_streams}"
    log_info "  Total Hours   : ${total_hours}h"
    log_info "  Total GB      : ${total_gb} GB"
    log_info "  Avg Duration  : ${avg_duration}h"
    
    # ── Update dashboard feed (data/recordings.json) ───────────────────────
    update_recordings_json || {
        log_error "Recording finished but its archive-index update failed"
        return 1
    }

    # ── Update Last Video ID (only when NOT quarantined as a short fragment) ──
    if [[ -n "${STREAM_VIDEO_ID:-}" && "${QUARANTINE_DECISION:-allow}" != "quarantine" ]]; then
        github_api_write "last_video_id.txt" "$STREAM_VIDEO_ID" "Record last video ID: ${STREAM_VIDEO_ID}" >/dev/null 2>&1 || true
    fi
    
    return 0
}

update_recordings_json() {
    local vid="${STREAM_VIDEO_ID:-}"
    [[ -z "$vid" ]] && return 0
    local expected="${CHANNEL_DISPLAY_NAME:-${RECORDER_NAME:-The Muslim Lantern}}"
    if [[ -n "${STREAM_CHANNEL:-}" ]] && [[ "${STREAM_CHANNEL}" != *"Muslim Lantern"* ]]; then
        log_warn "Skipping recordings.json, not ${expected}"
        return 0
    fi

    log_step "Updating data/recordings.json for dashboard..."

    local gofile_link="" pixeldrain_link="" archive_link="" mega_link="" st0807_link="" vikingfile_link=""
    if [[ -n "${GOFILE_LINKS:-}" ]]; then
        gofile_link=$(echo "${GOFILE_LINKS}" | tr ';' '\n' | head -1 | cut -d'|' -f2)
    fi
    if [[ -n "${PIXELDRAIN_LINKS:-}" ]]; then
        pixeldrain_link=$(echo "${PIXELDRAIN_LINKS}" | tr ';' '\n' | head -1 | cut -d'|' -f2)
    fi
    if [[ -n "${ARCHIVE_LINKS:-}" ]]; then
        archive_link=$(echo "${ARCHIVE_LINKS}" | tr ';' '\n' | head -1 | cut -d'|' -f2)
    fi
    if [[ -n "${MEGA_LINKS:-}" ]]; then
        mega_link=$(echo "${MEGA_LINKS}" | tr ';' '\n' | head -1 | cut -d'|' -f2)
    fi
    if [[ -n "${ST0807_LINKS:-}" ]]; then
        st0807_link=$(echo "${ST0807_LINKS}" | tr ';' '\n' | head -1 | cut -d'|' -f2)
    fi
    if [[ -n "${VIKINGFILE_LINKS:-}" ]]; then
        vikingfile_link=$(echo "${VIKINGFILE_LINKS}" | tr ';' '\n' | head -1 | cut -d'|' -f2)
    fi

    # All parts per host (H10): *_link stays the first part for existing
    # readers; *_links carries every part so split recordings are not
    # truncated to part 1 in the index repair/health key off.
    links_json() { jq -Rn --arg s "${1:-}" '$s | split(";") | map(select(length>0) | split("|") | {part: .[0], url: (.[1] // "")} | select(.url != ""))' 2>/dev/null || echo '[]'; }
    local gofile_links_json pixeldrain_links_json archive_links_json mega_links_json st0807_links_json vikingfile_links_json
    gofile_links_json=$(links_json "${GOFILE_LINKS:-}")
    pixeldrain_links_json=$(links_json "${PIXELDRAIN_LINKS:-}")
    archive_links_json=$(links_json "${ARCHIVE_LINKS:-}")
    mega_links_json=$(links_json "${MEGA_LINKS:-}")
    st0807_links_json=$(links_json "${ST0807_LINKS:-}")
    vikingfile_links_json=$(links_json "${VIKINGFILE_LINKS:-}")
    local index_status="complete"
    case "${INDEX_STATUS:-}" in provisional|complete) index_status="$INDEX_STATUS" ;; esac

    local archive_direct="" archive_node="" archive_chat_url=""
    if [[ -n "$archive_link" && "$archive_link" =~ archive\.org/details/([^/?#]+) ]]; then
        local arch_id="${BASH_REMATCH[1]}"
        local meta mp4 enc
        meta=$(curl -s -m 20 "https://archive.org/metadata/${arch_id}" 2>/dev/null || true)
        # chat_url only when chat.json really is in the Archive item —
        # verified from the same metadata, never guessed (2026-12-30).
        if echo "$meta" | jq -e 'any(.files[]?; .name == "chat.json")' >/dev/null 2>&1; then
            archive_chat_url="https://archive.org/download/${arch_id}/chat.json"
        fi
        mp4=$(echo "$meta" | jq -r '
            (.files // [])
            | map(select((.name|test("\\.(mp4|m4v|webm|mkv)$";"i")) and (.name|test("_thumb")|not)))
            | sort_by(.size|tonumber? // 0) | reverse | .[0].name // empty' 2>/dev/null || true)
        if [[ -n "$mp4" ]]; then
            enc=$(printf '%s' "$mp4" | jq -sRr @uri | sed 's/%2F/\//g')
            archive_direct="https://archive.org/download/${arch_id}/${enc}"
            archive_node=$(curl -s -o /dev/null -w "%{redirect_url}" -r 0-1 -m 15 "$archive_direct" 2>/dev/null || true)
        fi
    fi

    local month
    month=$(TZ='Asia/Karachi' date '+%Y-%m')
    # Public verdict fields (2026-12-28): mooda's halfway checks verify
    # VOD-as-main from the public index alone, no authenticated logs.
    # Only an explicitly-set, valid verdict is written; unset/invalid is
    # omitted from the patch so a re-run without the env preserves the
    # stored verdict instead of overwriting vod -> recording.
    local main_source="" vod_completeness=""
    case "${MAIN_SOURCE:-}" in vod|recording) main_source="$MAIN_SOURCE" ;; esac
    case "${VOD_COMPLETENESS:-}" in ok|partial|invalid) vod_completeness="$VOD_COMPLETENESS" ;; esac
    # chat_url whenever the chat was archived anywhere (2026-12-30):
    # RECORD_CHAT_URL alone left it empty when only the Archive/repo copy
    # landed. Fall back through each verified archived copy.
    local chat_url="${RECORD_CHAT_URL:-}"
    [[ -z "$chat_url" ]] && chat_url="${RECORD_CHAT_ARCHIVE:-}"
    if [[ -z "$chat_url" && -n "${RECORD_CHAT_REPO:-}" ]]; then
        chat_url="https://raw.githubusercontent.com/${GITHUB_REPOSITORY:-realcringe313-star/Stream-Recorder}/main/${RECORD_CHAT_REPO}"
    fi
    [[ -z "$chat_url" ]] && chat_url="$archive_chat_url"
    local entry
    entry=$(jq -n \
        --arg video_id "$vid" \
        --arg title "${STREAM_TITLE:-Unknown}" \
        --arg channel "${CHANNEL_DISPLAY_NAME:-${RECORDER_NAME:-The Muslim Lantern}}" \
        --arg video_url "${STREAM_URL:-}" \
        --arg thumbnail "${THUMBNAIL_CLOUD_URL:-${STREAM_THUMBNAIL:-}}" \
        --arg thumbnail_mega "${THUMBNAIL_MEGA_URL:-}" \
        --arg duration_sec "${RECORD_DURATION_SEC:-0}" \
        --arg duration_fmt "${RECORD_DURATION_FMT:-00:00:00}" \
        --arg size_bytes "${RECORD_SIZE_BYTES:-0}" \
        --arg size_human "${RECORD_SIZE_HUMAN:-0 B}" \
        --arg size_gb "${RECORD_SIZE_GB:-0}" \
        --arg resolution "${RECORD_RESOLUTION:-N/A}" \
        --arg date "$(TZ='Asia/Karachi' date '+%Y-%m-%d')" \
        --arg month "$month" \
        --arg gofile_link "$gofile_link" \
        --arg pixeldrain_link "$pixeldrain_link" \
        --arg archive_link "$archive_link" \
        --arg archive_direct "$archive_direct" \
        --arg archive_node "$archive_node" \
        --arg mega_link "$mega_link" \
        --arg st0807_link "$st0807_link" \
        --arg vikingfile_link "$vikingfile_link" \
        --arg chat_url "$chat_url" \
        --arg main_source "$main_source" \
        --arg vod_completeness "$vod_completeness" \
        --arg recording_backup_mega_link "${RECORDING_BACKUP_MEGA_LINK:-}" \
        --arg recording_backup_fallback_links "${RECORDING_BACKUP_FALLBACK_LINKS:-}" \
        --arg recorded_at "$(now_utc_iso)" \
        --arg index_status "$index_status" \
        --argjson gofile_links "$gofile_links_json" \
        --argjson pixeldrain_links "$pixeldrain_links_json" \
        --argjson archive_links "$archive_links_json" \
        --argjson mega_links "$mega_links_json" \
        --argjson st0807_links "$st0807_links_json" \
        --argjson vikingfile_links "$vikingfile_links_json" \
        '{
            video_id: $video_id,
            title: $title,
            channel: $channel,
            video_url: $video_url,
            thumbnail: $thumbnail,
            thumbnail_mega: $thumbnail_mega,
            duration_sec: ($duration_sec | tonumber? // 0),
            duration_fmt: $duration_fmt,
            size_bytes: ($size_bytes | tonumber? // 0),
            size_human: $size_human,
            size_gb: ($size_gb | tonumber? // 0),
            resolution: $resolution,
            date: $date,
            month: $month,
            gofile_link: $gofile_link,
            pixeldrain_link: $pixeldrain_link,
            archive_link: $archive_link,
            archive_direct: (if $archive_direct != "" then $archive_direct else null end),
            archive_node: (if $archive_node != "" then $archive_node else null end),
            mega_link: $mega_link,
            st0807_link: $st0807_link,
            vikingfile_link: $vikingfile_link,
            chat_url: $chat_url,
            main_source: (if $main_source != "" then $main_source else null end),
            vod_completeness: (if $vod_completeness != "" then $vod_completeness else null end),
            recording_backup_mega_link: (if $recording_backup_mega_link != "" then $recording_backup_mega_link else null end),
            recording_backup_fallback_links: (if $recording_backup_fallback_links != "" then $recording_backup_fallback_links else null end),
            recorded_at: $recorded_at,
            index_status: $index_status,
            gofile_links: $gofile_links,
            pixeldrain_links: $pixeldrain_links,
            archive_links: $archive_links,
            mega_links: $mega_links,
            st0807_links: $st0807_links,
            vikingfile_links: $vikingfile_links
        }')

    # Re-read and re-merge after a CAS conflict. Retrying the old merged
    # document would erase the concurrent writer; swallowing the error would
    # silently lose THIS recording while reporting a successful archive.
    local attempt max_attempts="${GH_WRITE_MAX_ATTEMPTS:-5}" existing merged rc
    for (( attempt=1; attempt<=max_attempts; attempt++ )); do
        local existing
        existing=$(github_api_read_content "data/recordings.json" 2>/dev/null) || {
            log_warn "recordings.json unreadable — skipping dashboard index update rather than risking a wipe"
            return 1
        }
        if ! echo "$existing" | jq -e 'type=="array"' >/dev/null 2>&1; then
            log_warn "recordings.json is not an array — skipping dashboard index update rather than risking a wipe"
            return 1
        fi

        # ── Quarantine gate: fragments & false captures never enter the gallery ──
        # (file is already uploaded to the clouds; only the index is protected)
        if ! quarantine_check "$vid" "${STREAM_TITLE:-Unknown}" "$(TZ='Asia/Karachi' date '+%Y-%m-%d')" "${RECORD_DURATION_SEC:-0}" "$existing"; then
            set_env "QUARANTINE_DECISION" "quarantine"
            set_env "QUARANTINE_REASON" "${QUARANTINE_REASON:-unknown}"
            return 0
        fi
        set_env "QUARANTINE_DECISION" "allow"
        if ! printf '%s' "$existing" | jq -e 'all(.[]; type == "object")' >/dev/null 2>&1; then
            log_warn "recordings.json contains non-object rows — refusing to rewrite it"
            return 1
        fi
        # An index refresh is not a replacement record: preserve enrichment
        # and mirror fields absent from this capture, and never duplicate an id.
        merged=$(printf '%s' "$existing" | jq --argjson e "$entry" '
            ($e | with_entries(select(.value != "" and .value != null and .value != 0 and .value != []))) as $patch
            | map(if .video_id == $e.video_id then
                    . * $patch
                    | if .index_status == "complete" and $patch.index_status == "provisional"
                      then .index_status = "complete" else . end
                  else . end)
            | if any(.[]; .video_id == $e.video_id) then . else [$e] + . end
            | map(
                (if .main_source then . else . + {main_source: "recording"} end)
                | (if .vod_completeness then . else . + {vod_completeness: "unknown"} end)
              )
        ' 2>/dev/null) || { log_warn "jq failed to build recordings.json update"; return 1; }
        if ! printf '%s' "$merged" | jq -e 'type=="array" and length > 0' >/dev/null 2>&1; then
            log_warn "computed recordings.json update is empty — refusing to write"
            return 1
        fi
        rc=0
        github_api_write "data/recordings.json" "$merged" "Dashboard: ${STREAM_TITLE:-recording}" || rc=$?
        if (( rc == 0 )); then
            return 0
        elif (( rc == 2 )) && (( attempt < max_attempts )); then
            log_warn "Archive index changed concurrently; rebuilding update (attempt $attempt/$max_attempts)"
            sleep "$attempt"
        else
            log_error "Could not persist the completed recording to data/recordings.json"
            return 1
        fi
    done
}

# ═══════════════════════════════════════════════════════════════════════════════
#  READ STATISTICS (used by weekly report)
# ═══════════════════════════════════════════════════════════════════════════════

read_stats() {
    local stats_content
    stats_content=$(github_api_read_content "stats.json" 2>/dev/null) || {
        echo '{"total_streams":0,"total_hours":0,"total_gb":0,"avg_duration_hours":0}'
        return 1
    }
    echo "$stats_content"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  UPLOAD CHAT FILE TO GITHUB PAGES
#  Saves chat.json to data/chats/{video_id}.json so the dashboard can load it
# ═══════════════════════════════════════════════════════════════════════════════



# ═══════════════════════════════════════════════════════════════════════════════
#  ENTRY POINT
# ═══════════════════════════════════════════════════════════════════════════════

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    update_stats
fi
