#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  STREAM RECORDER, SMART POST-PROCESSING & SPLITTING                          ║
# ║  Stage 1: Repair & optimize (remux → re-encode fallback)                     ║
# ║  Stage 2: Quality check & validation                                         ║
# ║  Stage 3: Smart splitting (30-min parts at keyframes)                        ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/utils.sh"

# ═══════════════════════════════════════════════════════════════════════════════
#  CONFIGURATION
# ═══════════════════════════════════════════════════════════════════════════════

RECORD_DIR="${RECORD_DIR:-/tmp/stream-recorder}"
PROCESSED_FILES=()

# ═══════════════════════════════════════════════════════════════════════════════
#  STAGE 1: REPAIR & OPTIMIZE
#  Try lossless remux first, then re-encode if needed
# ═══════════════════════════════════════════════════════════════════════════════

repair_and_optimize() {
    local input_file="$1"
    local output_file="$2"
    
    log_step "Stage 1: Repair & Optimize"
    log_info "  Input : $(basename "$input_file") ($(format_size "$(get_file_size "$input_file")"))"
    
    # ── Attempt 1: Lossless remux with faststart ────────────────────────────
    log_info "  Trying lossless remux (copy streams, add faststart)..."
    
    local remux_start
    remux_start=$(now_epoch)
    
    if ffmpeg -y -i "$input_file" \
        -c copy \
        -movflags +faststart \
        -fflags +genpts \
        -err_detect ignore_err \
        "$output_file" 2>/dev/null; then
        
        # Verify output is valid
        if [[ -f "$output_file" ]] && is_valid_video "$output_file"; then
            local elapsed=$(( $(now_epoch) - remux_start ))
            log_ok "  Lossless remux succeeded in ${elapsed}s"

            # ── Detect codec: VP9 in MP4 has poor browser support ─────────────
            local vcodec
            vcodec=$(ffprobe -v quiet -select_streams v:0 \
                -show_entries stream=codec_name -of csv=p=0 \
                "$output_file" 2>/dev/null)

            if [[ "$vcodec" == "vp9" ]] || [[ "$vcodec" == "vp8" ]] || [[ "$vcodec" == "av1" ]]; then
                # H6: a VP9 file beats no file. Skip the transcode when job
                # time or disk headroom is short, and bound it with a
                # timeout + veryfast so it can never eat the upload reserve.
                local job_elapsed=0 free_gb=9999 out_bytes=0
                [[ "${JOB_START_EPOCH:-}" =~ ^[0-9]+$ ]] && job_elapsed=$(( $(now_epoch) - JOB_START_EPOCH ))
                free_gb=$(df -Pk "$(dirname "$output_file")" 2>/dev/null | awk 'NR==2 {print int($4/1048576)}')
                [[ "$free_gb" =~ ^[0-9]+$ ]] || free_gb=9999
                out_bytes=$(get_file_size "$output_file"); [[ "$out_bytes" =~ ^[0-9]+$ ]] || out_bytes=0
                if (( job_elapsed > 300 * 60 )); then
                    log_warn "  Skipping H.264 transcode: ${job_elapsed}s of job time used, keeping ${vcodec} to protect upload reserve (H6)"
                elif (( free_gb * 1073741824 < out_bytes * 2 )); then
                    log_warn "  Skipping H.264 transcode: only ${free_gb} GB free for a $(format_size "$out_bytes") file, keeping ${vcodec} (H6)"
                else
                log_info "  ⚠️  VP9/VP8/AV1 codec detected, transcoding to H.264 for browser compatibility..."
                local h264_tmp="${output_file%.mp4}_h264tmp.mp4"
                local encode_start_h264
                encode_start_h264=$(now_epoch)

                if timeout "${TRANSCODE_TIMEOUT_SEC:-1200}" ffmpeg -y -i "$output_file" \
                    -c:v libx264 -crf "${REENCODE_CRF:-20}" -preset veryfast \
                    -c:a aac -b:a "${REENCODE_AUDIO_BITRATE:-192k}" \
                    -movflags +faststart \
                    "$h264_tmp" 2>/dev/null && is_valid_video "$h264_tmp"; then

                    mv -f "$h264_tmp" "$output_file"
                    local e2=$(( $(now_epoch) - encode_start_h264 ))
                    log_ok "  H.264 transcode complete in ${e2}s"
                    log_ok "  Output: $(basename "$output_file") ($(format_size "$(get_file_size "$output_file")"))"
                else
                    log_warn "  H.264 transcode failed/timed out, keeping VP9 (file may not play inline in Safari)"
                    mv -f "$h264_tmp" "${h264_tmp}.invalid" 2>/dev/null || true
                fi
                fi
            else
                log_info "  Codec: ${vcodec}, browser compatible ✅"
                log_info "  Output: $(basename "$output_file") ($(format_size "$(get_file_size "$output_file")"))"
            fi
            return 0
        else
            log_warn "  Remux output is invalid or corrupt, preserved as .invalid (H4)"
            mv -f "$output_file" "${output_file}.invalid" 2>/dev/null || true
        fi
    else
        log_warn "  Lossless remux failed, partial preserved as .invalid (H4)"
        mv -f "$output_file" "${output_file}.invalid" 2>/dev/null || true
    fi

    
    # ── Attempt 2: Re-encode with libx264 ────────────────────────────────────
    log_info "  Trying re-encode (libx264 CRF ${REENCODE_CRF:-18})..."
    
    local encode_start
    encode_start=$(now_epoch)
    
    if timeout "${TRANSCODE_TIMEOUT_SEC:-1200}" ffmpeg -y -i "$input_file" \
        -c:v libx264 -crf "${REENCODE_CRF:-18}" -preset "${REENCODE_PRESET:-medium}" \
        -c:a aac -b:a "${REENCODE_AUDIO_BITRATE:-192k}" \
        -movflags +faststart \
        -fflags +genpts \
        -err_detect ignore_err \
        -max_muxing_queue_size 4096 \
        "$output_file" 2>/dev/null; then
        
        if [[ -f "$output_file" ]] && is_valid_video "$output_file"; then
            local elapsed=$(( $(now_epoch) - encode_start ))
            log_ok "  Re-encode succeeded in ${elapsed}s"
            log_info "  Output: $(basename "$output_file") ($(format_size "$(get_file_size "$output_file")"))"
            return 0
        else
            log_warn "  Re-encode output is invalid, preserved as .invalid (H4)"
            mv -f "$output_file" "${output_file}.invalid" 2>/dev/null || true
        fi
    else
        log_warn "  Re-encode failed, partial preserved as .invalid (H4)"
        mv -f "$output_file" "${output_file}.invalid" 2>/dev/null || true
    fi
    
    # ── Attempt 3: Use raw file as-is ────────────────────────────────────────
    log_warn "  Both repair methods failed, using raw file as-is"
    cp "$input_file" "$output_file"
    
    if [[ -f "$output_file" ]]; then
        log_info "  Copied raw file: $(format_size "$(get_file_size "$output_file")")"
        return 0
    fi
    
    return 1
}

# ═══════════════════════════════════════════════════════════════════════════════
#  STAGE 2: QUALITY CHECK & METADATA
#  Validate output and extract technical details
# ═══════════════════════════════════════════════════════════════════════════════

quality_check() {
    local file="$1"
    
    log_step "Stage 2: Quality Check"
    
    if [[ ! -f "$file" ]]; then
        log_error "  File does not exist: $file"
        return 1
    fi
    
    local size duration resolution
    size=$(get_file_size "$file")
    duration=$(get_video_duration "$file")
    resolution=$(get_video_resolution "$file")
    
    log_info "  File      : $(basename "$file")"
    log_info "  Size      : $(format_size "$size")"
    log_info "  Duration  : $(format_duration "$duration") (${duration}s)"
    log_info "  Resolution: ${resolution}"
    
    # Export metadata
    set_env "RECORD_DURATION_SEC" "$duration"
    set_env "RECORD_DURATION_FMT" "$(format_duration "$duration")"
    set_env "RECORD_SIZE_BYTES" "$size"
    set_env "RECORD_SIZE_HUMAN" "$(format_size "$size")"
    set_env "RECORD_SIZE_GB" "$(format_size_gb "$size")"
    set_env "RECORD_RESOLUTION" "$resolution"
    
    set_output "duration_seconds" "$duration"
    set_output "duration_formatted" "$(format_duration "$duration")"
    set_output "file_size" "$(format_size "$size")"
    set_output "file_size_gb" "$(format_size_gb "$size")"
    set_output "resolution" "$resolution"
    
    # Warn if duration seems too short
    if (( duration < 60 )); then
        log_warn "  ⚠️ Recording is less than 1 minute, may be incomplete"
    fi
    
    log_ok "  Quality check passed"
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════════
#  STAGE 3: SMART SPLITTING
#  Split into 30-minute parts at keyframe boundaries
# ═══════════════════════════════════════════════════════════════════════════════

smart_split() {
    local input_file="$1"
    local output_dir="$2"
    local max_segment_sec=$(( ${SEGMENT_DURATION_MIN:-30} * 60 ))
    
    log_step "Stage 3: File Handling"
    
    # Check if user wants the whole file without splitting
    if [[ "${KEEP_WHOLE_FILE:-true}" == "true" ]]; then
        log_info "  KEEP_WHOLE_FILE=true, uploading as ONE complete file (no splitting)"
        PROCESSED_FILES+=("$input_file")
        set_env "RECORD_PARTS" "1"
        set_output "parts_count" "1"
        return 0
    fi
    
    # Get video duration
    local duration
    duration=$(get_video_duration "$input_file")
    
    log_info "  Video duration : $(format_duration "$duration")"
    log_info "  Split threshold: $(format_duration "$max_segment_sec") (${SEGMENT_DURATION_MIN:-30} minutes)"
    
    # Check if splitting is needed
    if (( duration <= max_segment_sec )); then
        log_info "  Duration is within threshold, no splitting needed"
        PROCESSED_FILES+=("$input_file")
        set_env "RECORD_PARTS" "1"
        set_output "parts_count" "1"
        return 0
    fi
    
    # Calculate expected parts
    local expected_parts=$(( (duration + max_segment_sec - 1) / max_segment_sec ))
    log_info "  Splitting into ~${expected_parts} parts of ${SEGMENT_DURATION_MIN:-30} minutes each"
    
    # Get base filename without extension
    local base_name
    base_name=$(basename "$input_file" .mp4)
    
    # Split using ffmpeg segment
    log_info "  Running ffmpeg segment split..."
    
    if ffmpeg -y -i "$input_file" \
        -c copy \
        -map 0 \
        -f segment \
        -segment_time "$max_segment_sec" \
        -segment_format mp4 \
        -reset_timestamps 1 \
        -movflags +faststart \
        "${output_dir}/${base_name}_part%03d.mp4" 2>/dev/null; then
        
        # Collect split files
        local part_count=0
        while IFS= read -r part_file; do
            if [[ -f "$part_file" ]] && is_valid_video "$part_file" 500; then
                PROCESSED_FILES+=("$part_file")
                (( ++part_count ))
                local psize
                psize=$(get_file_size "$part_file")
                log_info "  Part ${part_count}: $(basename "$part_file") ($(format_size "$psize"))"
            fi
        done < <(find "$output_dir" -name "${base_name}_part*.mp4" -type f | sort)
        
        if (( part_count > 0 )); then
            # H4: parts must cover the input duration before the unsplit
            # file may be deleted; a short split keeps the whole file.
            local parts_dur=0 pd
            for part_file in "${PROCESSED_FILES[@]}"; do
                pd=$(get_video_duration "$part_file" 2>/dev/null || echo 0)
                [[ "$pd" =~ ^[0-9]+$ ]] || pd=0
                parts_dur=$(( parts_dur + pd ))
            done
            local split_tol=$(( part_count + duration / 100 )); (( split_tol > 30 )) && split_tol=30
            if (( duration > 0 && parts_dur + split_tol >= duration )); then
                log_ok "  Split into ${part_count} parts, duration verified (${parts_dur}s vs ${duration}s)"
                set_env "RECORD_PARTS" "$part_count"
                set_output "parts_count" "$part_count"
                rm -f "$input_file"
                return 0
            fi
            log_warn "  Split parts cover only ${parts_dur}s of ${duration}s; keeping unsplit file, parts preserved (H4)"
            PROCESSED_FILES=("$input_file")
            set_env "RECORD_PARTS" "1"
            set_output "parts_count" "1"
            return 0
        else
            log_warn "  Split produced no valid parts"
        fi
    else
        log_warn "  ffmpeg segment split failed"
    fi
    
    # Fallback: keep unsplit file
    log_warn "  Splitting failed, keeping as single file"
    PROCESSED_FILES+=("$input_file")
    set_env "RECORD_PARTS" "1"
    set_output "parts_count" "1"
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════════
#  MAIN ORCHESTRATOR
# ═══════════════════════════════════════════════════════════════════════════════

post_process() {
    log_header "POST-PROCESSING ENGINE"
    
    local raw_file="${RECORDING_RAW_FILE:-}"
    
    if [[ -z "$raw_file" ]] || [[ ! -f "$raw_file" ]]; then
        log_error "No raw recording file found (RECORDING_RAW_FILE not set or file missing)"
        return 1
    fi
    
    local process_start
    process_start=$(now_epoch)
    
    log_info "Input file: $(basename "$raw_file")"
    log_info "Input size: $(format_size "$(get_file_size "$raw_file")")"
    log_info "Started at: $(now_pkt)"
    
    # Derive output filename
    local base_name
    base_name=$(basename "$raw_file" | sed 's/_raw\././')
    local processed_file="${RECORD_DIR}/${base_name}"
    
    # ── Stage 0: Pre-flight integrity check (FIX #13) ────────────────────────
    # If yt-dlp was killed by SIGTERM mid-fragment with --no-part, the raw
    # file may have a damaged moov atom, ffmpeg -c copy will "succeed" on
    # it but produce a non-seekable output. Try to recover BEFORE remux.
    if ! is_valid_video "$raw_file"; then
        log_warn "Raw file failed pre-flight validation, attempting recovery"
        if ! recover_broken_video "$raw_file"; then
            log_error "Raw file is structurally damaged beyond recovery, cannot continue"
            return 1
        fi
    fi

    # ── Stage 1: Repair & Optimize ───────────────────────────────────────────
    log_separator
    if ! repair_and_optimize "$raw_file" "$processed_file"; then
        log_error "Stage 1 failed, cannot continue"
        return 1
    fi
    
    # H4: raw deleted ONLY after processed duration covers raw duration.
    # A short processed file falls back to a raw copy; raw is preserved.
    if [[ "$raw_file" != "$processed_file" ]] && [[ -f "$raw_file" ]]; then
        local raw_dur proc_dur raw_tol
        raw_dur=$(get_video_duration "$raw_file" 2>/dev/null || echo 0)
        proc_dur=$(get_video_duration "$processed_file" 2>/dev/null || echo 0)
        [[ "$raw_dur" =~ ^[0-9]+$ ]] || raw_dur=0
        [[ "$proc_dur" =~ ^[0-9]+$ ]] || proc_dur=0
        raw_tol=$(( 2 + raw_dur / 100 )); (( raw_tol > 30 )) && raw_tol=30
        if (( raw_dur > 0 && proc_dur + raw_tol >= raw_dur )); then
            rm -f "$raw_file"
            log_info "Raw removed after duration verify (processed ${proc_dur}s vs raw ${raw_dur}s)"
        elif (( raw_dur > 0 )); then
            log_warn "Processed ${proc_dur}s shorter than raw ${raw_dur}s; using raw copy, raw preserved (H4)"
            cp -f "$raw_file" "$processed_file"
        else
            log_warn "Raw duration unverifiable; raw preserved (H4)"
        fi
    fi
    
    # ── Stage 2: Quality Check ───────────────────────────────────────────────
    log_separator
    if ! quality_check "$processed_file"; then
        log_error "Stage 2 failed, file is invalid"
        return 1
    fi
    
    # ── Stage 3: Smart Splitting ─────────────────────────────────────────────
    log_separator
    if ! smart_split "$processed_file" "$RECORD_DIR"; then
        log_error "Stage 3 failed"
        return 1
    fi
    
    # ── Stage 3.5: Compressed Version (REMOVED) ──────────────────────────────
    # Per user request: only HD-quality videos are kept. The 480p compressed
    # variant has been removed from the pipeline entirely. No additional encode
    # pass, no extra uploads, no extra storage usage.
    
    # ── Stage 4: Ensure Thumbnail (for Discord embed only, NOT uploaded to cloud) ──
    if [[ "${SAVE_THUMBNAIL:-true}" == "true" ]]; then
        log_separator
        log_step "Checking Thumbnail (for Discord only)..."
        
        # If detection already saved a valid local thumbnail, keep it, DON'T re-download
        # (YouTube returns a gray placeholder after stream ends / for private streams)
        local existing_thumb="${LOCAL_THUMBNAIL_PATH:-}"
        if [[ -s "$existing_thumb" ]]; then
            local existing_size
            existing_size=$(wc -c < "$existing_thumb" | tr -d ' ')
            if (( existing_size > 5000 )); then
                log_ok "Using thumbnail from detection phase (${existing_size} bytes), skipping re-download"
            else
                log_warn "Existing thumbnail too small (${existing_size}b), trying re-download"
                existing_thumb=""
            fi
        else
            existing_thumb=""
        fi
        
        # Only re-download if we don't have a valid local copy
        if [[ -z "$existing_thumb" ]] && [[ -n "${STREAM_THUMBNAIL:-}" ]]; then
            local thumb_ext="jpg"
            [[ "$STREAM_THUMBNAIL" == *".webp"* ]] && thumb_ext="webp"
            local thumb_file="${RECORD_DIR}/${base_name}_thumbnail.${thumb_ext}"
            
            if curl -sL --max-time 15 -o "$thumb_file" "$STREAM_THUMBNAIL"; then
                if [[ -s "$thumb_file" ]]; then
                    local dl_size
                    dl_size=$(wc -c < "$thumb_file" | tr -d ' ')
                    if (( dl_size > 5000 )); then
                        log_ok "Thumbnail downloaded (${dl_size} bytes)"
                        set_env "LOCAL_THUMBNAIL_PATH" "$thumb_file"
                    else
                        log_warn "Downloaded thumbnail is a placeholder (${dl_size}b), discarding"
                        rm -f "$thumb_file"
                    fi
                else
                    log_warn "Downloaded thumbnail is empty"
                    rm -f "$thumb_file"
                fi
            else
                log_warn "Failed to download thumbnail"
            fi
        fi
    fi
    
    # ── Summary ──────────────────────────────────────────────────────────────
    local process_elapsed=$(( $(now_epoch) - process_start ))
    
    log_separator
    log_ok "═══ POST-PROCESSING COMPLETE ═══"
    log_info "  Processing time : $(format_duration_human "$process_elapsed")"
    log_info "  Output files    : ${#PROCESSED_FILES[@]}"
    
    local total_output_size=0
    for f in "${PROCESSED_FILES[@]}"; do
        local fsize
        fsize=$(get_file_size "$f")
        (( total_output_size += fsize ))
        log_info "  → $(basename "$f") ($(format_size "$fsize"))"
    done
    
    log_info "  Total size      : $(format_size "$total_output_size")"
    
    # Export the files list for upload
    local files_list=""
    for f in "${PROCESSED_FILES[@]}"; do
        files_list+="${f}|"
    done
    files_list="${files_list%|}"  # Remove trailing pipe
    
    set_env "PROCESSED_FILES_LIST" "$files_list"
    set_env "PROCESSED_FILES_COUNT" "${#PROCESSED_FILES[@]}"
    set_env "PROCESSING_TIME_SEC" "$process_elapsed"
    set_env "PROCESSING_TIME_FMT" "$(format_duration_human "$process_elapsed")"
    set_env "PROCESS_ELAPSED" "$(format_duration_human "$process_elapsed")"
    set_env "TOTAL_OUTPUT_SIZE" "$total_output_size"
    set_env "TOTAL_OUTPUT_SIZE_HUMAN" "$(format_size "$total_output_size")"
    
    set_output "processed_files" "$files_list"
    set_output "parts_count" "${#PROCESSED_FILES[@]}"
    set_output "processing_time" "$(format_duration_human "$process_elapsed")"
    set_output "total_size" "$(format_size "$total_output_size")"
    
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════════
#  ENTRY POINT
# ═══════════════════════════════════════════════════════════════════════════════

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    post_process
fi
