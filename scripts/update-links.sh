#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  STREAM RECORDER, IMMUTABLE LINKS ARCHIVE                                    ║
# ║  Permanently logs every recording with all download links to links.txt.      ║
# ║  New entries are prepended (newest first). Entries are never deleted.        ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/utils.sh"

# ═══════════════════════════════════════════════════════════════════════════════
#  UPDATE LINKS ARCHIVE
# ═══════════════════════════════════════════════════════════════════════════════

update_links() {
    log_header "UPDATING LINKS ARCHIVE"
    
    local stream_title="${STREAM_TITLE:-Unknown Stream}"
    local stream_channel="${CHANNEL_DISPLAY_NAME:-${RECORDER_NAME:-The Muslim Lantern}}"
    local expected_channel="${CHANNEL_DISPLAY_NAME:-${RECORDER_NAME:-The Muslim Lantern}}"
    if [[ -n "${STREAM_CHANNEL:-}" ]] && [[ "${STREAM_CHANNEL}" != *"${expected_channel}"* ]] && [[ "${STREAM_CHANNEL}" != *"Muslim Lantern"* ]]; then
        log_warn "Skipping links.txt update, channel '${STREAM_CHANNEL}' is not ${expected_channel}"
        return 0
    fi
    local stream_url="${STREAM_URL:-N/A}"
    local duration_fmt="${RECORD_DURATION_FMT:-00:00:00}"
    local size_human="${RECORD_SIZE_HUMAN:-0 B}"
    local size_gb="${RECORD_SIZE_GB:-0.00}"
    local parts="${RECORD_PARTS:-1}"
    local current_date
    current_date=$(now_pkt)
    local upload_count="${UPLOAD_SUCCESS_COUNT:-0}"
    local upload_total="${UPLOAD_EXPECTED_COUNT:-${UPLOAD_TOTAL_SERVICES:-4}}"
    
    # ── Build new entry ──────────────────────────────────────────────────────
    log_step "Building links entry..."
    
    local safe_title
    safe_title=$(sanitize_filename "$stream_title")
    
    local entry=""
    entry+="========================================\n"
    entry+="Date:     ${current_date}\n"
    entry+="Title:    ${stream_title}\n"
    entry+="Channel:  ${stream_channel}\n"
    entry+="File:     ${safe_title} (${parts} part(s))\n"
    entry+="URL:      ${stream_url}\n"
    entry+="Duration: ${duration_fmt}\n"
    entry+="Size:     ${size_human} (${size_gb} GB)\n"
    # HOW it was captured — the permanent record answers "CDP or cookies?"
    if [[ -n "${RECORD_METHOD_DESC:-}" ]]; then
        entry+="Method:   ${RECORD_METHOD_DESC} [${RECORD_METHOD_TOOL:-unknown} / ${RECORD_METHOD_AUTH:-unknown}]\n"
    fi
    if [[ -n "${RECORD_CHAT_URL:-}" ]]; then
        entry+="Chat:     ${RECORD_CHAT_URL} (${RECORD_CHAT_MESSAGES:-?} msgs)\n"
    fi
    entry+="Uploads:  ${upload_count}/${upload_total}\n"
    if [[ -n "${THUMBNAIL_CLOUD_URL:-}" ]]; then
        entry+="Thumbnail: ${THUMBNAIL_CLOUD_URL}\n"
    fi
    if [[ -n "${THUMBNAIL_MEGA_URL:-}" ]]; then
        entry+="ThumbnailMEGA: ${THUMBNAIL_MEGA_URL}\n"
    fi
    if [[ -n "${RECORD_DISCORD_MSG_ID:-}" ]]; then
        entry+="MsgID:    ${RECORD_DISCORD_MSG_ID}\n"
    fi
    entry+="--- Links ---\n"
    
    # Add Gofile links
    if [[ -n "${GOFILE_LINKS:-}" ]]; then
        IFS=';' read -ra g_entries <<< "$GOFILE_LINKS"
        for g_entry in "${g_entries[@]}"; do
            local g_part g_link
            g_part=$(echo "$g_entry" | cut -d'|' -f1)
            g_link=$(echo "$g_entry" | cut -d'|' -f2)
            [[ -n "$g_link" ]] && entry+="[gofile:${g_part}] ${g_link}\n"
        done
    fi
    
    # Add MEGA.nz links
    if [[ -n "${MEGA_LINKS:-}" ]]; then
        IFS=';' read -ra mega_entries <<< "$MEGA_LINKS"
        for mega_entry in "${mega_entries[@]}"; do
            local mega_part mega_link
            mega_part=$(echo "$mega_entry" | cut -d'|' -f1)
            mega_link=$(echo "$mega_entry" | cut -d'|' -f2)
            [[ -n "$mega_link" ]] && entry+="[mega:${mega_part}] ${mega_link} (PERMANENT)\n"
        done
    fi
    
    # Add Pixeldrain links
    if [[ -n "${PIXELDRAIN_LINKS:-}" ]]; then
        IFS=';' read -ra p_entries <<< "$PIXELDRAIN_LINKS"
        for p_entry in "${p_entries[@]}"; do
            local p_part p_link
            p_part=$(echo "$p_entry" | cut -d'|' -f1)
            p_link=$(echo "$p_entry" | cut -d'|' -f2)
            [[ -n "$p_link" ]] && entry+="[pixeldrain:${p_part}] ${p_link}\n"
        done
    fi
    
    # Add Archive.org links
    if [[ -n "${ARCHIVE_LINKS:-}" ]]; then
        IFS=';' read -ra a_entries <<< "$ARCHIVE_LINKS"
        for a_entry in "${a_entries[@]}"; do
            local a_part a_link
            a_part=$(echo "$a_entry" | cut -d'|' -f1)
            a_link=$(echo "$a_entry" | cut -d'|' -f2)
            [[ -n "$a_link" ]] && entry+="[archive:${a_part}] ${a_link} (PERMANENT)\n"
        done
    fi

    # Add 0807.st links
    if [[ -n "${ST0807_LINKS:-}" ]]; then
        IFS=';' read -ra s_entries <<< "$ST0807_LINKS"
        for s_entry in "${s_entries[@]}"; do
            local s_part s_link
            s_part=$(echo "$s_entry" | cut -d'|' -f1)
            s_link=$(echo "$s_entry" | cut -d'|' -f2)
            [[ -n "$s_link" ]] && entry+="[0807:${s_part}] ${s_link}\n"
        done
    fi

    # Add VikingFile links
    if [[ -n "${VIKINGFILE_LINKS:-}" ]]; then
        IFS=';' read -ra v_entries <<< "$VIKINGFILE_LINKS"
        for v_entry in "${v_entries[@]}"; do
            local v_part v_link
            v_part=$(echo "$v_entry" | cut -d'|' -f1)
            v_link=$(echo "$v_entry" | cut -d'|' -f2)
            [[ -n "$v_link" ]] && entry+="[vikingfile:${v_part}] ${v_link}\n"
        done
    fi
    
    entry+="========================================\n"
    
    log_info "Entry preview:"
    printf '%b' "$entry" | head -20
    
    # ── Read existing links.txt ──────────────────────────────────────────────
    log_step "Reading existing links.txt..."
    
    # A failed read is NOT an empty archive. In particular, a 503/timeout must
    # never initialize a replacement links.txt and erase the permanent record.
    local existing_links attempt max_attempts="${GH_WRITE_MAX_ATTEMPTS:-5}" rc
    for (( attempt=1; attempt<=max_attempts; attempt++ )); do
        existing_links=$(github_api_read_content "links.txt") || {
            log_error "links.txt unreadable — refusing to replace the permanent archive"
            return 1
        }
        local new_content
        if printf '%b' "$existing_links" | head -1 | grep -q "^#"; then
            local header_end header body
            header_end=$(printf '%b' "$existing_links" | grep -n "^$" | head -1 | cut -d: -f1) || true
            if [[ -n "$header_end" ]]; then
                header=$(printf '%b' "$existing_links" | head -n "$header_end")
                body=$(printf '%b' "$existing_links" | tail -n +"$((header_end + 1))")
                new_content="${header}\n\n$(printf '%b' "$entry")\n${body}"
            else
                new_content="$(printf '%b' "$entry")\n${existing_links}"
            fi
        else
            new_content="$(printf '%b' "$entry")\n${existing_links}"
        fi
        log_step "Saving links.txt to GitHub..."
        rc=0
        github_api_write "links.txt" "$(printf '%b' "$new_content")" "New recording: ${stream_title}, $(TZ='Asia/Karachi' date '+%Y-%m-%d')" || rc=$?
        if (( rc == 0 )); then
            log_ok "Links archive updated successfully"
            return 0
        elif (( rc == 2 )) && (( attempt < max_attempts )); then
            log_warn "Links archive changed concurrently; rebuilding prepend ($attempt/$max_attempts)"
            sleep "$attempt"
        else
            log_error "Failed to update links.txt; permanent archive was not replaced from a failed read"
            return 1
        fi
    done
}

# ═══════════════════════════════════════════════════════════════════════════════
#  UPDATE data/recordings.json  (the gallery's source of truth)
# ═══════════════════════════════════════════════════════════════════════════════
#  Appends a structured entry for the new recording so it appears in the website
#  gallery automatically, no manual editing. Keyed by the Archive identifier so
#  re-runs update in place instead of duplicating. Uses the first Pixeldrain and
#  Archive links captured during upload.
update_recordings_json() {
    log_header " UPDATING data/recordings.json (gallery)"

    # ── Pull first link of each provider from the "part|url;part|url" strings ──
    first_link() { echo "$1" | cut -d';' -f1 | cut -d'|' -f2; }

    local archive_link pixeldrain_link gofile_link mega_link st0807_link vikingfile_link
    archive_link=$(first_link "${ARCHIVE_LINKS:-}")
    pixeldrain_link=$(first_link "${PIXELDRAIN_LINKS:-}")
    gofile_link=$(first_link "${GOFILE_LINKS:-}")
    mega_link=$(first_link "${MEGA_LINKS:-}")
    st0807_link=$(first_link "${ST0807_LINKS:-}")
    vikingfile_link=$(first_link "${VIKINGFILE_LINKS:-}")

    # Need at least an Archive link (permanent, drives the player + unique id).
    if [[ -z "$archive_link" ]]; then
        log_warn "No Archive link, skipping recordings.json update"
        return 0
    fi

    # Unique id = the Archive identifier (e.g. tml-2026-05-xxxx-123456).
    local rec_id
    rec_id=$(echo "$archive_link" | sed -E 's#.*/details/##; s#/.*##')
    [[ -z "$rec_id" ]] && { log_warn "Could not derive recording id"; return 0; }

    local video_id="${STREAM_VIDEO_ID:-${DETECTED_VIDEO_ID:-}}"
    local video_url="${STREAM_URL:-}"
    local title="${STREAM_TITLE:-Recording}"
    local date_str; date_str=$(TZ='Asia/Karachi' date '+%Y-%m-%d')
    local month_str="${date_str:0:7}"
    local dur_fmt="${RECORD_DURATION_FMT:-}"
    local dur_sec="${RECORD_DURATION_SEC:-0}"
    local size_human="${RECORD_SIZE_HUMAN:-}"
    local size_bytes="${RECORD_SIZE_BYTES:-0}"
    local resolution="${RECORD_RESOLUTION:-1920x1080}"
    local recorded_at; recorded_at=$(date -u '+%Y-%m-%dT%H:%M:%S.000Z')

    # ── Resolve fast Archive playback URLs (skip the 302 redirect at play time) ─
    # archive_direct = the /download/<id>/<file>.mp4 URL (always valid)
    # archive_node   = the direct storage-node URL (fastest; resolved via 302)
    local archive_direct="" archive_node=""
    if [[ -n "$archive_link" ]]; then
        local meta
        meta=$(curl -s -m 30 "https://archive.org/metadata/${rec_id}" 2>/dev/null) || meta=""
        local mp4
        mp4=$(echo "$meta" | jq -r '
            (.files // [])
            | map(select((.name|test("\\.(mp4|m4v|webm|mkv)$";"i")) and (.name|test("_thumb")|not)))
            | sort_by(.size|tonumber? // 0) | reverse | .[0].name // empty' 2>/dev/null)
        if [[ -n "$mp4" ]]; then
            # URL-encode each path segment
            local enc
            enc=$(printf '%s' "$mp4" | jq -sRr @uri | sed 's/%2F/\//g')
            archive_direct="https://archive.org/download/${rec_id}/${enc}"
            archive_node=$(curl -s -o /dev/null -w "%{redirect_url}" -r 0-1 -m 20 "$archive_direct" 2>/dev/null) || archive_node=""
        fi
    fi

    # All parts per host (H10), same shape as update-stats.sh.
    links_json() { jq -Rn --arg s "${1:-}" '$s | split(";") | map(select(length>0) | split("|") | {part: .[0], url: (.[1] // "")} | select(.url != ""))' 2>/dev/null || echo '[]'; }
    local gofile_links_json pixeldrain_links_json archive_links_json mega_links_json st0807_links_json vikingfile_links_json
    gofile_links_json=$(links_json "${GOFILE_LINKS:-}")
    pixeldrain_links_json=$(links_json "${PIXELDRAIN_LINKS:-}")
    archive_links_json=$(links_json "${ARCHIVE_LINKS:-}")
    mega_links_json=$(links_json "${MEGA_LINKS:-}")
    st0807_links_json=$(links_json "${ST0807_LINKS:-}")
    vikingfile_links_json=$(links_json "${VIKINGFILE_LINKS:-}")
    local archive_ident="" thumb_url=""
    if [[ "$archive_link" =~ archive\.org/details/([^/?#]+) ]]; then
        archive_ident="${BASH_REMATCH[1]}"
        thumb_url="https://archive.org/services/img/${archive_ident}"
    fi

    # CAS read-merge-write (H10): on a conflict another writer landed first;
    # re-read and rebuild instead of abandoning this recording's links.
    # chat_url is deliberately NOT written here: chat-archiver/update-stats
    # own it (verified, H9), this writer must not race them with a stale copy.
    local attempt max_attempts="${GH_WRITE_MAX_ATTEMPTS:-5}" current updated rc
    for (( attempt=1; attempt<=max_attempts; attempt++ )); do
        current=$(github_api_read_content "data/recordings.json" 2>/dev/null) || {
            log_warn "recordings.json unreadable — skipping gallery index update rather than risking a wipe"
            return 1
        }
        if ! echo "$current" | jq -e 'type=="array"' >/dev/null 2>&1; then
            log_warn "recordings.json is not an array — skipping gallery index update rather than risking a wipe"
            return 1
        fi
        if ! quarantine_check "$video_id" "$title" "$date_str" "${dur_sec:-0}" "$current"; then
            log_warn "Gallery index protected — capture quarantined (${QUARANTINE_REASON:-unknown})"
            return 0
        fi
        updated=$(echo "$current" | jq \
            --arg vid "$video_id" \
            --arg vurl "$video_url" \
            --arg title "$title" \
            --arg date "$date_str" \
            --arg month "$month_str" \
            --arg durf "$dur_fmt" \
            --argjson durs "${dur_sec:-0}" \
            --arg sizeh "$size_human" \
            --argjson sizeb "${size_bytes:-0}" \
            --arg res "$resolution" \
            --arg arch "$archive_link" \
            --arg archdir "$archive_direct" \
            --arg archnode "$archive_node" \
            --arg pd "$pixeldrain_link" \
            --arg gof "$gofile_link" \
            --arg mega "$mega_link" \
            --arg st0807 "$st0807_link" \
            --arg viking "$vikingfile_link" \
            --arg mainsrc "${MAIN_SOURCE:-}" \
            --arg vodcomp "${VOD_COMPLETENESS:-}" \
            --arg recmega "${RECORDING_BACKUP_MEGA_LINK:-}" \
            --arg recfb "${RECORDING_BACKUP_FALLBACK_LINKS:-}" \
            --arg thumb "$thumb_url" \
            --arg rec "$recorded_at" \
            --argjson gofile_links "$gofile_links_json" \
            --argjson pixeldrain_links "$pixeldrain_links_json" \
            --argjson archive_links "$archive_links_json" \
            --argjson mega_links "$mega_links_json" \
            --argjson st0807_links "$st0807_links_json" \
            --argjson vikingfile_links "$vikingfile_links_json" '
            ([ .[] | select(.video_id == $vid) ][0] // {}) as $old
            | ({
                video_id: $vid,
                title: $title,
                channel: "The Muslim Lantern",
                video_url: $vurl,
                thumbnail: $thumb,
                duration_sec: $durs,
                duration_fmt: $durf,
                size_bytes: $sizeb,
                size_human: $sizeh,
                size_gb: (($sizeb // 0) / 1073741824 * 10000 | round / 10000),
                resolution: $res,
                date: $date,
                month: $month,
                archive_link: $arch,
                archive_direct: $archdir,
                archive_node: $archnode,
                pixeldrain_link: $pd,
                gofile_link: $gof,
                mega_link: $mega,
                st0807_link: $st0807,
                vikingfile_link: $viking,
                gofile_links: $gofile_links,
                pixeldrain_links: $pixeldrain_links,
                archive_links: $archive_links,
                mega_links: $mega_links,
                st0807_links: $st0807_links,
                vikingfile_links: $vikingfile_links,
                main_source: (if $mainsrc == "vod" or $mainsrc == "recording" then $mainsrc else null end),
                vod_completeness: (if $vodcomp == "ok" or $vodcomp == "partial" or $vodcomp == "invalid" then $vodcomp else null end),
                recording_backup_mega_link: $recmega,
                recording_backup_fallback_links: $recfb,
                recorded_at: $rec
              } | with_entries(select(.value != "" and .value != null and .value != 0 and .value != []))) as $new
            | [ ($old * $new) ] + [ .[] | select(.video_id != $vid) ]
            | sort_by(.date) | reverse
        ') || { log_warn "jq failed to build recordings.json"; return 0; }
        rc=0
        github_api_write "data/recordings.json" "$updated" "Gallery: add ${title}, ${date_str}" || rc=$?
        if (( rc == 0 )); then
            log_ok "recordings.json updated, gallery will show the new recording"
            return 0
        elif (( rc == 2 )) && (( attempt < max_attempts )); then
            log_warn "Gallery index changed concurrently; rebuilding update (attempt $attempt/$max_attempts)"
            sleep "$attempt"
        else
            log_warn "Failed to update recordings.json, will retry next run"
            return 0
        fi
    done
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════════
#  READ LINKS (used by refresh and weekly report)
# ═══════════════════════════════════════════════════════════════════════════════

read_links() {
    github_api_read_content "links.txt" 2>/dev/null || echo ""
}

# ═══════════════════════════════════════════════════════════════════════════════
#  ENTRY POINT
# ═══════════════════════════════════════════════════════════════════════════════

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    update_links
    # NOTE: the recordings.json gallery write lives in update_links() above
    # (canonical schema, keyed by YouTube video_id). update-stats.sh owns
    # stats.json plus its own recordings upsert; both merges are
    # preserve-first ($old * $new) so enriched fields survive either path.
fi
