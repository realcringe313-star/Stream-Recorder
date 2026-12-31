#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  MIRROR REPAIR, Restore missing/dead mirrors from any surviving copy      ║
# ║  Reads data/recordings.json, downloads a surviving copy (Archive, direct,       ║
# ║  Pixeldrain, GitHub, MEGA), verifies size/duration, reuploads, updates index.            ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/utils.sh"
source "$SCRIPT_DIR/upload-clouds.sh"

REPAIR_DIR="${REPAIR_DIR:-/tmp/stream-repair}"
# FORCE=true skips all "alive" checks, always re-uploads every mirror.
# Useful when links appear alive (HTTP 200) but are actually expired.
FORCE_REPAIR="${FORCE_REPAIR:-false}"
mkdir -p "$REPAIR_DIR"

# Returns 0 alive, 1 dead/missing (re-upload), 2 unverifiable (leave alone).
_is_gofile_alive() {
    local url="$1"
    [[ -z "$url" ]] && return 1
    # FORCE mode = always consider dead (force re-upload)
    [[ "${FORCE_REPAIR:-false}" == "true" ]] && return 1
    [[ -z "$(gofile_code_from_url "$url")" ]] && return 1
    local state
    state=$(gofile_check_state "$url" 20)
    case "$state" in
        alive) return 0 ;;
        dead)  return 1 ;;
        *)     return 2 ;;
    esac
}

_is_pixeldrain_alive() {
    local url="$1"
    [[ -z "$url" ]] && return 1
    [[ "${FORCE_REPAIR:-false}" == "true" ]] && return 1
    local id
    id=$(grep -oE 'pixeldrain\.com/u/[A-Za-z0-9_-]+' <<< "$url" | cut -d/ -f3 | head -1)
    [[ -z "$id" ]] && return 1
    local info success
    info=$(curl -s --max-time 20 "https://pixeldrain.com/api/file/${id}/info" 2>/dev/null) || return 1
    # Require an EXPLICIT success:true — empty/non-JSON bodies must NOT
    # default to alive (dead links were skipped forever, never repaired).
    success=$(jq -r '.success // false' <<< "$info" 2>/dev/null) || return 1
    [[ "$success" == "true" ]]
}

# Returns 0 alive, 1 dead/missing (re-upload), 2 unverifiable (leave alone).
_is_st0807_alive() {
    local url="$1"
    [[ -z "$url" ]] && return 1
    [[ "${FORCE_REPAIR:-false}" == "true" ]] && return 1
    local state
    state=$(dropdrive_check_state "$url" 20)
    case "$state" in
        alive) return 0 ;;
        dead)  return 1 ;;
        *)     return 2 ;;
    esac
}

# Returns 0 alive, 1 dead/missing (re-upload), 2 unverifiable (leave alone).
# Three states on purpose: until 2026-10-14 "unverifiable" (the check-file
# array was mis-parsed) counted as dead, so the same three newest recordings
# were re-uploaded to VikingFile every single day, each counting as a
# "repair" and exhausting MAX_ITEMS before older recordings were reached.
_is_vikingfile_alive() {
    local url="$1"
    [[ -z "$url" ]] && return 1
    [[ "${FORCE_REPAIR:-false}" == "true" ]] && return 1
    local hash
    hash=$(echo "$url" | sed -n 's#.*vikingfile.com/f/\([^/?#]*\).*#\1#p')
    [[ -z "$hash" ]] && return 1
    local info state
    info=$(curl -s --max-time 20 -X POST "https://vikingfile.com/api/check-file" -F "hash=${hash}" 2>/dev/null) || info=""
    state=$(vikingfile_exist_state "$info")
    case "$state" in
        alive) return 0 ;;
        dead)  return 1 ;;
        *)     return 2 ;;
    esac
}

# Returns 0 alive, 1 dead/missing (re-upload), 2 unverifiable (leave alone).
# H7: a well-formed but DEAD mega link was never repaired; need_mega only
# fired on empty/malformed. Same public-API proof mirror-health.sh uses.
_is_mega_alive() {
    local url="$1"
    [[ -z "$url" ]] && return 1
    [[ "${FORCE_REPAIR:-false}" == "true" ]] && return 1
    local handle resp api1 api2
    handle=$(echo "$url" | sed -n 's|.*mega\.nz/#!\([^!]*\)!.*|\1|p')
    [[ -z "$handle" ]] && handle=$(echo "$url" | sed -n 's|.*/file/\([^#/]*\)[#/].*|\1|p')
    [[ -z "$handle" ]] && handle=$(echo "$url" | sed -n 's|.*/file/\([^/?#]*\).*|\1|p')
    [[ -z "$handle" ]] && return 1
    api1="https://g.api.mega"".co.nz/cs?id=0"
    api2="https://api.mega"".co.nz/cs?id=0"
    resp=$(curl -sS --max-time 20 "$api1" \
        -d "[{\"a\":\"g\",\"p\":\"${handle}\"}]" 2>/dev/null || true)
    if [[ -z "$resp" ]]; then
        resp=$(curl -sS --max-time 20 "$api2" \
            -d "[{\"a\":\"g\",\"p\":\"${handle}\"}]" 2>/dev/null || true)
    fi
    case "$resp" in
        *'"s"'*) return 0 ;;
        *'-'[0-9]*) return 1 ;;
        *) return 2 ;;
    esac
}

# Returns 0 alive, 1 dead/missing (re-upload), 2 unverifiable (leave alone).
# Archive.org was the repair SOURCE only; a dead Archive item itself was
# never restored (H7).
_is_archive_alive() {
    local url="$1"
    [[ -z "$url" ]] && return 1
    [[ "${FORCE_REPAIR:-false}" == "true" ]] && return 1
    local archive_id
    archive_id=$(_archive_id_from_url "$url")
    [[ -z "$archive_id" || "$archive_id" == "$url" ]] && return 1
    local tmp code meta_url
    tmp=$(mktemp)
    meta_url="https://archive"".org/metadata/${archive_id}"
    code=$(curl -sS --max-time 30 -o "$tmp" -w '%{http_code}' \
        "$meta_url" 2>/dev/null) || code="000"
    if [[ "$code" == "404" || "$code" == "410" ]]; then rm -f "$tmp"; return 1; fi
    if [[ "$code" != "200" ]]; then rm -f "$tmp"; return 2; fi
    if jq -e '[.files[]? | select(.name | test("\\.(mp4|m4v|webm|mkv)$"; "i"))] | length > 0' \
            "$tmp" >/dev/null 2>&1; then
        rm -f "$tmp"; return 0
    fi
    rm -f "$tmp"
    return 1
}

# Verify a downloaded surviving copy before re-uploading it anywhere:
# non-trivial size, audio+video streams, and duration close to the index
# duration (a truncated/wrong file must not become the new permanent copy).
_verify_repair_source() {
    local file="$1" expected_duration="${2:-0}" expected_size="${3:-0}"
    [[ -s "$file" ]] || return 1
    local size
    size=$(get_file_size "$file")
    (( size > 100000 )) || { log_warn "  Source too small: ${size} bytes" >&2; return 1; }
    if [[ "$expected_size" =~ ^[0-9]+$ ]] && (( expected_size > 0 )); then
        if (( size * 5 < expected_size * 2 )); then
            log_warn "  Source size ${size} is <40% of indexed ${expected_size}" >&2
            return 1
        fi
    fi
    if command -v ffprobe >/dev/null 2>&1; then
        local probe duration streams
        probe=$(ffprobe -v error -show_entries format=duration \
            -show_entries stream=codec_type -of json "$file" 2>/dev/null) || return 1
        duration=$(jq -r '.format.duration // 0' <<< "$probe" 2>/dev/null || echo 0)
        streams=$(jq -r '[.streams[]?.codec_type] | join(",")' <<< "$probe" 2>/dev/null || echo "")
        [[ "$streams" == *video* && "$streams" == *audio* ]] || {
            log_warn "  Source streams incomplete: ${streams:-none}" >&2; return 1; }
        awk -v d="$duration" 'BEGIN{exit !(d > 5)}' || {
            log_warn "  Source duration unreadable/too short: ${duration}" >&2; return 1; }
        if [[ "$expected_duration" =~ ^[0-9]+$ ]] && (( expected_duration > 0 )); then
            awk -v d="$duration" -v e="$expected_duration" \
                'BEGIN{exit !(d >= e*0.85 && d <= e*1.15)}' || {
                log_warn "  Source duration ${duration}s vs indexed ${expected_duration}s" >&2
                return 1; }
        fi
        log_info "  Source verified: ${size} bytes, ${duration}s, ${streams}" >&2
    else
        log_warn "  ffprobe unavailable, size-only source verification" >&2
    fi
    return 0
}

_download_url_file() {
    local url="$1" out="$2"
    rm -f "$out"
    aria2c -x 8 -s 8 -k 1M --max-tries=5 --retry-wait=5 \
        --dir="$(dirname "$out")" --out="$(basename "$out")" "$url" >/dev/null 2>&1 || \
    curl -fL --retry 3 --max-time 7200 -o "$out" "$url" >/dev/null 2>&1
    [[ -s "$out" ]]
}

# Download from the first surviving copy that verifies. Archive is one
# source among several now, not the only one (H7).
# Args: archive_link archive_direct pixeldrain mega github title exp_dur exp_size
_download_surviving_source() {
    local archive_link="$1" archive_direct="$2" pixel="$3" mega="$4" github="$5"
    local title="$6" expected_duration="${7:-0}" expected_size="${8:-0}"
    local safe out url pixel_id
    safe=$(make_safe_filename "$(sanitize_filename "$title").mp4")
    out="${REPAIR_DIR}/${safe}"
    if [[ -n "$archive_link" ]]; then
        local file=""
        if file=$(_download_archive_file "$archive_link" "$title" | tail -n 1) \
                && [[ -n "$file" ]] && _verify_repair_source "$file" "$expected_duration" "$expected_size"; then
            echo "$file"; return 0
        fi
        [[ -n "${file:-}" ]] && rm -f "$file"
        log_warn "  Archive source unavailable/unverified, trying surviving copies" >&2
    fi
    local -a direct_urls=()
    [[ -n "$archive_direct" ]] && direct_urls+=("$archive_direct")
    if [[ -n "$pixel" ]]; then
        pixel_id=$(grep -oE 'pixeldrain\.com/u/[A-Za-z0-9_-]+' <<< "$pixel" | cut -d/ -f3 | head -1)
        [[ -n "$pixel_id" ]] && direct_urls+=("https://pixeldrain"".com/api/file/${pixel_id}?download")
    fi
    [[ -n "$github" ]] && direct_urls+=("$github")
    for url in "${direct_urls[@]}"; do
        log_info "  Surviving-copy source: ${url%%\?*}" >&2
        if _download_url_file "$url" "$out" \
                && _verify_repair_source "$out" "$expected_duration" "$expected_size"; then
            echo "$out"; return 0
        fi
        rm -f "$out"
    done
    if [[ -n "$mega" ]] && command -v mega-get >/dev/null 2>&1; then
        log_info "  Surviving-copy source: MEGA" >&2
        rm -f "$out"
        if (cd "$REPAIR_DIR" && timeout 7200 mega-get "$mega" "$safe" >/dev/null 2>&1) \
                && _verify_repair_source "$out" "$expected_duration" "$expected_size"; then
            echo "$out"; return 0
        fi
        rm -f "$out"
    fi
    return 1
}

_archive_id_from_url() {
    sed -E 's#.*archive\.org/details/([^/?#]+).*#\1#' <<< "$1"
}

_archive_best_file_url() {
    local archive_link="$1"
    local archive_id
    archive_id=$(_archive_id_from_url "$archive_link")
    [[ -z "$archive_id" || "$archive_id" == "$archive_link" ]] && return 1

    local metadata selected
    metadata=$(curl -fsS --max-time 30 "https://archive.org/metadata/${archive_id}" 2>/dev/null) || return 1
    selected=$(jq -r '
      [.files[]?
       | select(.name | test("\\.(mp4|m4v|webm|mkv)$"; "i"))
       | select(.name | test("(_thumb|_ia_thumb)"; "i") | not)
       | . + {score: (
           (if (.name|test("\\.mp4$";"i")) then 120 else 0 end) +
           (if ((.format // "")|test("MPEG4|h\\.264|h264";"i")) then 60 else 0 end) +
           (if (.name|test("compressed";"i")|not) then 30 else 0 end) +
           (((.size // "0")|tonumber? // 0) / 1000000000)
         )}
      ] | sort_by(.score) | reverse | .[0].name // empty
    ' <<< "$metadata" 2>/dev/null)
    [[ -z "$selected" ]] && return 1

    local encoded
    # Pass via env, never interpolate into the Python program: archive
    # filenames containing quotes/newlines broke the old '''$var''' heredoc.
    encoded=$(SELECTED="$selected" python3 -c 'import os,urllib.parse; print("/".join(urllib.parse.quote(p) for p in os.environ["SELECTED"].split("/")))') || return 1
    [[ -z "$encoded" ]] && return 1
    echo "https://archive.org/download/${archive_id}/${encoded}"
}

_download_archive_file() {
    local archive_link="$1"
    local title="$2"
    local url filename out
    url=$(_archive_best_file_url "$archive_link") || return 1
    filename=$(basename "${url%%\?*}")
    # Pass via env (see above): unquoting must survive quotes/newlines.
    filename=$(FILENAME="$filename" python3 -c 'import os,urllib.parse; print(urllib.parse.unquote(os.environ["FILENAME"]))') || filename=""
    [[ -z "$filename" ]] && filename="$(sanitize_filename "$title").mp4"
    out="${REPAIR_DIR}/$(make_safe_filename "$filename")"

    log_info "  Archive source: $url" >&2
    log_info "  Downloading to: $out" >&2
    if [[ ! -s "$out" ]]; then
        aria2c -x 8 -s 8 -k 1M --max-tries=5 --retry-wait=5 --dir="$REPAIR_DIR" --out="$(basename "$out")" "$url" >/dev/null 2>&1 || \
        curl -fL --retry 3 --max-time 7200 -o "$out" "$url"
    fi
    [[ -s "$out" ]] || return 1
    echo "$out"
}

_update_recording_links() {
    local video_id="$1" gofile="$2" pixel="$3" mega="$4" st0807="$5" viking="$6" archive="${7:-}" archive_direct="${8:-}"
    local attempt max_attempts="${GH_WRITE_MAX_ATTEMPTS:-5}" current updated rc
    for (( attempt=1; attempt<=max_attempts; attempt++ )); do
        # In CI the repository is authoritative. Never substitute an old
        # checkout after an API failure and overwrite newer remote mirrors.
        current=$(github_api_read_content "data/recordings.json") || {
            log_error "  recordings.json unreadable — refusing repair write"
            return 1
        }
        if ! jq -e 'type == "array" and length > 0 and all(.[]; type == "object")' <<< "$current" >/dev/null 2>&1; then
            log_error "  recordings.json invalid/empty — refusing repair write"
            return 1
        fi
        if ! jq -e --arg id "$video_id" 'any(.[]; .video_id == $id)' <<< "$current" >/dev/null; then
            log_error "  repair target disappeared from the index: $video_id"
            return 1
        fi
        updated=$(jq \
          --arg id "$video_id" \
          --arg gofile "$gofile" \
          --arg pixel "$pixel" \
          --arg mega "$mega" \
          --arg st0807 "${st0807:-}" \
          --arg viking "${viking:-}" \
          --arg archive "${archive:-}" \
          --arg archive_direct "${archive_direct:-}" \
          --arg checked "$(now_utc_iso)" \
          'map(if (.video_id == $id) then
              . + {
                gofile_link: (if $gofile != "" then $gofile else (.gofile_link // "") end),
                pixeldrain_link: (if $pixel != "" then $pixel else (.pixeldrain_link // "") end),
                mega_link: (if $mega != "" then $mega else (.mega_link // "") end),
                st0807_link: (if $st0807 != "" then $st0807 else (.st0807_link // "") end),
                vikingfile_link: (if $viking != "" then $viking else (.vikingfile_link // "") end),
                archive_link: (if $archive != "" then $archive else (.archive_link // "") end),
                archive_direct: (if $archive_direct != "" then $archive_direct else (.archive_direct // "") end),
                mirrors_repaired_at: $checked
              }
            else . end)' <<< "$current") || return 1
        rc=0
        github_api_write "data/recordings.json" "$updated" "Mirror repair: ${video_id}" || rc=$?
        if (( rc == 0 )); then return 0; fi
        if (( rc != 2 )) || (( attempt == max_attempts )); then return 1; fi
        log_warn "  Index changed during repair; rebuilding from fresh data ($attempt/$max_attempts)"
        sleep "$attempt"
    done
}

repair_mirrors() {
    log_header "MIRROR REPAIR FROM SURVIVING COPIES"

    local target_video="${TARGET_VIDEO_ID:-}"
    local max_items="${MAX_ITEMS:-3}"
    # MAX_ITEMS counts SUCCESSFUL repairs. If one host rejects every upload
    # (0807.st, 2026-09..10) a run would otherwise download the Archive.org
    # source of every candidate (~10 GB/day) and fail on each. Bound the
    # number of candidates that reach the download/upload stage too.
    local max_attempts="${MAX_ATTEMPTS:-$(( max_items * 2 ))}"
    local attempted=0
    local dry_run="${DRY_RUN:-false}"
    local destinations="${DESTINATIONS:-archive,gofile,pixeldrain,mega,st0807,vikingfile}"

    # ── Force mode is a single-recording tool, never a bulk pass (2026-10-24) ──
    # `repair-mirrors.yml` declares `force_repair` with `default: "true"`, and
    # mirror-health.yml dispatches it with `{"ref":"main"}` and no inputs, so
    # GitHub injected that default and EVERY automated repair ran forced. Force
    # mode marks every mirror dead, so each pass re-uploaded all five mirrors of
    # the first MAX_ITEMS candidates — data/recordings.json is newest-first, so
    # that is always the same six newest recordings, four times a day. The other
    # 14 recordings were only ever reached by the once-daily schedule, and every
    # published link (Discord/links.txt/feeds) was replaced under it.
    # Force stays available where it is meaningful: a targeted repair
    # (TARGET_VIDEO_ID) that re-uploads one recording's mirrors.
    if [[ "${FORCE_REPAIR:-false}" == "true" && -z "$target_video" ]]; then
        log_warn "FORCE_REPAIR ignored: force mode requires TARGET_VIDEO_ID (an untargeted forced pass re-uploads every mirror of the first MAX_ITEMS recordings and starves the rest of the archive)"
        FORCE_REPAIR=false
    fi
    # Older workflow YAML still passes DESTINATIONS=gofile,pixeldrain,mega.
    # Keep the new hosts in the repair set unless the caller opted out.
    if [[ "${ST0807_SKIP:-false}" != "true" && "$destinations" != *st0807* && "$destinations" != *0807* ]]; then
        destinations="${destinations},st0807"
    fi
    if [[ "${VIKINGFILE_SKIP:-false}" != "true" && "$destinations" != *vikingfile* && "$destinations" != *viking* ]]; then
        destinations="${destinations},vikingfile"
    fi
    # H7: Archive is a repair destination too, not only the source.
    if [[ "${ARCHIVE_SKIP:-false}" != "true" && "$destinations" != *archive* ]]; then
        destinations="${destinations},archive"
    fi

    local records
    records=$(github_api_read_content "data/recordings.json" 2>/dev/null) || records="$(cat data/recordings.json 2>/dev/null || echo '[]')"

    local candidates
    # Pass the id via --arg: interpolating TARGET_VIDEO_ID into the jq
    # program breaks on quotes/backslashes (injection).
    # Rotation (2026-10-24): MAX_ITEMS caps how many recordings one pass may
    # repair, and data/recordings.json is newest-first — so a pass that simply
    # stopped at the first N candidates needing repair re-touched the newest
    # recordings every run and never reached the tail (14 of 20 recordings were
    # never repaired while the newest six were re-uploaded 4×/day). Order by
    # mirrors_repaired_at instead: never repaired first, then oldest, with file
    # order as the deterministic tie-break, so consecutive passes walk the
    # archive and every temporary mirror is refreshed inside its TTL.
    local order='to_entries | sort_by([(.value.mirrors_repaired_at // ""), .key]) | map(.value)'
    if [[ -n "$target_video" ]]; then
        candidates=$(jq --arg v "$target_video" "map(select(.video_id == \$v)) | $order" <<< "$records") || candidates="[]"
    else
        candidates=$(jq "$order" <<< "$records") || candidates="[]"
    fi
    local count
    count=$(jq 'length' <<< "$candidates")
    log_info "Candidates (any surviving copy can be the source): $count"

    local repaired=0 checked=0 permanent_unmet=0
    local idx=0
    while (( idx < count && repaired < max_items )); do
        local rec video_id title archive_link archive_direct_old gofile_old pixel_old mega_old st0807_old viking_old github_old expected_duration expected_size
        rec=$(jq ".[$idx]" <<< "$candidates")
        video_id=$(jq -r '.video_id // empty' <<< "$rec")
        title=$(jq -r '.title // "recording"' <<< "$rec")
        archive_link=$(jq -r '.archive_link // empty' <<< "$rec")
        gofile_old=$(jq -r '.gofile_link // empty' <<< "$rec")
        pixel_old=$(jq -r '.pixeldrain_link // empty' <<< "$rec")
        mega_old=$(jq -r '.mega_link // empty' <<< "$rec")
        st0807_old=$(jq -r '.st0807_link // empty' <<< "$rec")
        viking_old=$(jq -r '.vikingfile_link // empty' <<< "$rec")
        archive_direct_old=$(jq -r '.archive_direct // empty' <<< "$rec")
        github_old=$(jq -r '.github_release // .github_direct // empty' <<< "$rec")
        expected_duration=$(jq -r '.duration_sec // 0' <<< "$rec")
        expected_size=$(jq -r '.size_bytes // 0' <<< "$rec")
        ((++idx)); ((++checked))

        log_separator
        log_info "Checking: ${video_id}, ${title}"

        local need_archive=false need_gofile=false need_pixel=false need_mega=false need_st0807=false need_viking=false
        if [[ "$destinations" == *gofile* ]]; then
            local gofile_rc=0
            _is_gofile_alive "$gofile_old" || gofile_rc=$?
            case "$gofile_rc" in
                1) need_gofile=true ;;
                2) log_warn "  Gofile: API check unverifiable for ${gofile_old} — keeping the existing link (no re-upload)" ;;
            esac
        fi
        if [[ "$destinations" == *pixeldrain* ]]; then
            _is_pixeldrain_alive "$pixel_old" || need_pixel=true
        fi
        if [[ "$destinations" == *archive* ]]; then
            local archive_rc=0
            _is_archive_alive "$archive_link" || archive_rc=$?
            case "$archive_rc" in
                1) need_archive=true ;;
                2) log_warn "  Archive: check unverifiable, keeping existing link (no re-upload)" ;;
            esac
        fi
        if [[ "$destinations" == *mega* ]]; then
            local mega_rc=0
            _is_mega_alive "$mega_old" || mega_rc=$?
            case "$mega_rc" in
                1) need_mega=true ;;
                2) log_warn "  MEGA: check unverifiable, keeping existing link (no re-upload)" ;;
            esac
        fi
        if [[ "$destinations" == *st0807* || "$destinations" == *0807* ]]; then
            local st0807_rc=0
            _is_st0807_alive "$st0807_old" || st0807_rc=$?
            case "$st0807_rc" in
                1) need_st0807=true ;;
                2) log_warn "  DropDrive/0807: check unverifiable for ${st0807_old} — keeping the existing link (no re-upload)" ;;
            esac
        fi
        if [[ "$destinations" == *vikingfile* || "$destinations" == *viking* ]]; then
            local viking_rc=0
            _is_vikingfile_alive "$viking_old" || viking_rc=$?
            case "$viking_rc" in
                1) need_viking=true ;;
                2) log_warn "  VikingFile: check-file unverifiable for ${viking_old} — keeping the existing link (no re-upload)" ;;
            esac
        fi

        if [[ "$need_archive" != true && "$need_gofile" != true && "$need_pixel" != true && "$need_mega" != true && "$need_st0807" != true && "$need_viking" != true ]]; then
            log_ok "  Mirrors already present/alive, skipping"
            continue
        fi

        log_warn "  Needs repair: archive=${need_archive}, gofile=${need_gofile}, pixeldrain=${need_pixel}, mega=${need_mega}, 0807=${need_st0807}, vikingfile=${need_viking}"
        if [[ "$dry_run" == "true" ]]; then
            continue
        fi
        if (( attempted >= max_attempts )); then
            log_warn "  Attempt budget reached (MAX_ATTEMPTS=${max_attempts}) — left for the next run"
            continue
        fi
        attempted=$((attempted + 1))

        local file
        if ! file=$(_download_surviving_source "$archive_link" "$archive_direct_old" "$pixel_old" "$mega_old" "$github_old" "$title" "$expected_duration" "$expected_size" | tail -n 1) || [[ -z "$file" || ! -s "$file" ]]; then
            log_error "  No surviving copy could be downloaded and verified for ${video_id}"
            if [[ "$need_archive" == true || "$need_mega" == true ]]; then
                permanent_unmet=$((permanent_unmet + 1))
            fi
            continue
        fi
        log_ok "  Download ready: $(basename "$file") ($(format_size "$(get_file_size "$file")"))"

        local new_archive="" new_archive_direct="" new_gofile="" new_pixel="" new_mega="" new_st0807="" new_viking=""
        if [[ "$need_archive" == true ]]; then
            ARCHIVE_LINKS=()
            if STREAM_VIDEO_ID="$video_id" ARCHIVE_SKIP_CHAT=true upload_to_archive "$file" "HD"; then
                new_archive=$(printf '%s' "${ARCHIVE_LINKS[0]:-}" | cut -d'|' -f2 || true)
                local archive_id_new
                archive_id_new=$(printf '%s' "${ARCHIVE_LINKS[0]:-}" | cut -d'|' -f3 || true)
                if [[ -n "$archive_id_new" ]]; then
                    new_archive_direct="https://archive.org/download/${archive_id_new}/$(make_safe_filename "$(basename "$file")")"
                fi
            else
                log_warn "  Archive upload failed for ${video_id}"
            fi
        fi
        if [[ "$need_gofile" == true ]]; then
            GOFILE_LINKS=()
            if upload_to_gofile "$file" "HD"; then
                new_gofile=$(printf '%s' "${GOFILE_LINKS[0]:-}" | cut -d'|' -f2 || true)
            else
                log_warn "  Gofile upload failed for ${video_id}"
            fi
        fi
        if [[ "$need_pixel" == true ]]; then
            PIXELDRAIN_LINKS=()
            if upload_to_pixeldrain "$file" "HD"; then
                new_pixel=$(printf '%s' "${PIXELDRAIN_LINKS[0]:-}" | cut -d'|' -f2 || true)
            else
                log_warn "  Pixeldrain upload failed for ${video_id}"
            fi
        fi
        if [[ "$need_mega" == true ]]; then
            MEGA_LINKS=()
            MEGA_SECRET_EMAIL="${MEGA_SECRET_EMAIL:-${MEGA_EMAIL:-}}"
            MEGA_SECRET_PASSWORD="${MEGA_SECRET_PASSWORD:-${MEGA_PASSWORD:-}}"
            export MEGA_SECRET_EMAIL MEGA_SECRET_PASSWORD
            if upload_to_mega_with_failover "$file" "HD"; then
                new_mega=$(printf '%s' "${MEGA_LINKS[0]:-}" | cut -d'|' -f2 || true)
            else
                log_warn "  MEGA upload failed for ${video_id}"
            fi
        fi

        if [[ "$need_st0807" == true ]]; then
            ST0807_LINKS=()
            if upload_to_st0807 "$file" "HD"; then
                new_st0807=$(printf '%s' "${ST0807_LINKS[0]:-}" | cut -d'|' -f2 || true)
            else
                log_warn "  0807.st upload failed for ${video_id}"
            fi
        fi
        if [[ "$need_viking" == true ]]; then
            VIKINGFILE_LINKS=()
            if upload_to_vikingfile "$file" "HD"; then
                new_viking=$(printf '%s' "${VIKINGFILE_LINKS[0]:-}" | cut -d'|' -f2 || true)
            else
                log_warn "  VikingFile upload failed for ${video_id}"
            fi
        fi

        if [[ "$need_archive" == true && -z "$new_archive" ]] || [[ "$need_mega" == true && -z "$new_mega" ]]; then
            permanent_unmet=$((permanent_unmet + 1))
            log_warn "  Permanent copy still missing for ${video_id} (archive need=${need_archive}, mega need=${need_mega})"
        fi
        if [[ -n "$new_archive$new_gofile$new_pixel$new_mega$new_st0807$new_viking" ]]; then
            if _update_recording_links "$video_id" "$new_gofile" "$new_pixel" "$new_mega" "$new_st0807" "$new_viking" "$new_archive" "$new_archive_direct"; then
                repaired=$((repaired + 1))
                log_ok "  Repaired and persisted mirrors for ${video_id}"
            else
                log_error "  Upload produced links but persistence failed for ${video_id}; not counted as repaired"
            fi
        else
            log_warn "  No new mirrors produced"
        fi

        # Free the downloaded source before the next candidate — multi-GB
        # files accumulate in /tmp and can exhaust the runner disk (2026-09-02).
        rm -f "${file:-}"
    done

    log_separator
    log_ok "Mirror repair complete: checked=${checked}, attempted=${attempted}, repaired=${repaired}, permanent_unmet=${permanent_unmet}"
    append_summary "- Mirror repair: checked ${checked}, attempted ${attempted}, repaired ${repaired}, permanent_unmet ${permanent_unmet} (MAX_ITEMS=${max_items}, MAX_ATTEMPTS=${max_attempts}, FORCE_REPAIR=${FORCE_REPAIR:-false}, TARGET=${target_video:-none})"
    # H7: attempted repairs that still leave a permanent copy missing (or
    # produced nothing at all) must not conclude green/silent. Backlog
    # beyond MAX_ITEMS is not a failure; it is next run's work.
    if (( permanent_unmet > 0 )); then
        log_error "Mirror repair incomplete: ${permanent_unmet} recording(s) still missing a permanent Archive/MEGA copy after repair"
        return 1
    fi
    if (( attempted > 0 && repaired == 0 )); then
        log_error "Mirror repair produced no repaired recordings from ${attempted} attempt(s)"
        return 1
    fi
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    repair_mirrors
fi
