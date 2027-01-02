#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  STREAM RECORDER, MULTI-CLOUD REDUNDANCY UPLOAD                              ║
# ║  Uploads every recording to multiple independent cloud services:             ║
# ║    1. Gofile, No account needed, 10-day retention                            ║
# ║    2. Pixeldrain, 60 days, 10GB/file, download links                         ║
# ║    3. Archive.org, PERMANENT, never expires, full metadata                   ║
# ║    4. MEGA.nz, PERMANENT, 20GB free, auto-rotating accounts                  ║
# ║  Each upload is independent, one failure doesn't stop the others.            ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/utils.sh"

# ═══════════════════════════════════════════════════════════════════════════════
#  RESULT TRACKING
# ═══════════════════════════════════════════════════════════════════════════════

GOFILE_LINKS=()
MEGA_LINKS=()
ARCHIVE_LINKS=()
PIXELDRAIN_LINKS=()
ST0807_LINKS=()
VIKINGFILE_LINKS=()
UPLOAD_SUCCESS_COUNT=0
UPLOAD_TOTAL_SERVICES=6
UPLOAD_START_TIME=""

# ═══════════════════════════════════════════════════════════════════════════════
#  HELPER: safe filename (strip emoji + special chars for cloud URLs)
# ═══════════════════════════════════════════════════════════════════════════════

make_safe_filename() {
    local raw="$1"
    local safe
    # Remove non-printable (emoji), keep alphanum + ._- space, replace space with _
    safe=$(echo "$raw" \
        | LC_ALL=C sed 's/[^[:print:]]//g' \
        | sed 's/[^a-zA-Z0-9._\-]/_/g' \
        | sed 's/__*/_/g' \
        | cut -c1-200)
    [[ -z "$safe" ]] && safe="recording_$(date +%s).mp4"
    echo "$safe"
}

# Copy [offset, offset+length) from src into dest without dd bs=1 (too slow on GB files).
_slice_file() {
    local src="$1" dest="$2" offset="$3" length="$4"
    python3 - "$src" "$dest" "$offset" "$length" <<'PY'
import sys
src, dest, offset, length = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
with open(src, "rb") as f, open(dest, "wb") as o:
    f.seek(offset)
    remaining = length
    while remaining:
        buf = f.read(min(8 * 1024 * 1024, remaining))
        if not buf:
            break
        o.write(buf)
        remaining -= len(buf)
PY
}

# ═══════════════════════════════════════════════════════════════════════════════
#  SERVICE 1: GOFILE UPLOAD
#  2026 API: anonymous one-shot uploads are DEAD (error-createFolderResponse).
#  Working flow (verified live): POST /accounts mints a token, then upload
#  with Authorization: Bearer. GOFILE_API_KEY (a real account token) wins if
#  set; otherwise ONE guest account is minted per run and reused for every
#  file — the docs explicitly say never mint an account per upload.
# ═══════════════════════════════════════════════════════════════════════════════

GOFILE_GUEST_TOKEN=""

_gofile_token() {
    # Echoes a usable bearer token; empty string on failure.
    if [[ -n "${GOFILE_API_KEY:-}" ]]; then
        echo "${GOFILE_API_KEY}"
        return 0
    fi
    if [[ -n "$GOFILE_GUEST_TOKEN" ]]; then
        echo "$GOFILE_GUEST_TOKEN"
        return 0
    fi
    local resp
    resp=$(curl -s --max-time 30 -X POST "https://api.gofile.io/accounts" \
        -H "Content-Type: application/json" -d '{}' 2>/dev/null) || true
    local tok
    tok=$(echo "$resp" | jq -r '.data.token // empty' 2>/dev/null)
    if [[ -n "$tok" ]]; then
        GOFILE_GUEST_TOKEN="$tok"
        echo "$tok"
        return 0
    fi
    log_warn "  Gofile: could not mint guest account (${resp:0:120})"
    return 1
}

upload_to_gofile() {
    local file="$1"
    local part_name="$2"

    log_info "  Gofile: Uploading $(basename "$file") ($(format_size "$(get_file_size "$file")"))..."

    local max_retries="${GOFILE_MAX_RETRIES:-3}"
    local attempt=1

    local -a endpoints=(
        "https://upload.gofile.io/uploadfile"
        "https://upload-eu-par.gofile.io/uploadfile"
        "https://upload-na-phx.gofile.io/uploadfile"
        "https://upload-ap-sgp.gofile.io/uploadfile"
    )
    local endpoint_idx=0

    # Token once per call site; _gofile_token caches across files in the run.
    local token
    token=$(_gofile_token) || { log_error "  Gofile: no account token available"; return 1; }

    while (( attempt <= max_retries )); do
        local endpoint="${endpoints[$endpoint_idx]:-${endpoints[0]}}"
        local upload_start upload_response
        upload_start=$(now_epoch)

        log_debug "  Gofile attempt ${attempt}/${max_retries} on ${endpoint}"

        upload_response=$(curl -sS --max-time "${UPLOAD_TIMEOUT:-3600}" \
            -H "Authorization: Bearer ${token}" \
            -F "file=@\"${file}\"" \
            "$endpoint" 2>&1) || true

        local upload_elapsed=$(( $(now_epoch) - upload_start ))

        # New API: success carries .data.downloadPage directly (no .status wrapper).
        local download_page file_code
        download_page=$(echo "$upload_response" | jq -r '.data.downloadPage // empty' 2>/dev/null)
        file_code=$(echo "$upload_response"    | jq -r '.data.code // .data.fileId // empty' 2>/dev/null)

        if [[ -n "$download_page" || -n "$file_code" ]]; then
            local link="${download_page:-https://gofile.io/d/${file_code}}"
            local speed fsize
            fsize=$(get_file_size "$file")
            (( upload_elapsed > 0 )) && speed=$(format_size $(( fsize / upload_elapsed ))) || speed="instant"
            log_ok "  Gofile: ✅ Upload complete, ${upload_elapsed}s (${speed}/s)"
            log_info "  Gofile: Link → ${link}"
            GOFILE_LINKS+=("${part_name}|${link}")
            return 0
        fi

        # Expired/invalid token mid-run → re-mint once and keep going.
        if echo "$upload_response" | grep -q 'error-token'; then
            log_warn "  Gofile: token rejected, minting a fresh guest account..."
            GOFILE_GUEST_TOKEN=""
            token=$(_gofile_token) || break
        fi

        log_warn "  Gofile: Upload failed on ${endpoint} (attempt ${attempt}), ${upload_response:0:200}"
        (( ++attempt ))
        endpoint_idx=$(( (endpoint_idx + 1) % ${#endpoints[@]} ))
        sleep 5
    done

    log_error "  Gofile: ❌ All ${max_retries} attempts/endpoints failed"
    return 1
}

# ═══════════════════════════════════════════════════════════════════════════════
#  SERVICE 2: PIXELDRAIN UPLOAD
#  Fast CDN, API-based, 60-day retention
#
#  ROOT CAUSE OF PAST FAILURES:
#   • Without API key: PUT requests are REJECTED (401 Unauthorized)
#   • Fix: use POST multipart for anonymous uploads; PUT only with API key
#   • Also: emoji in filename breaks the PUT URL → use safe ASCII filename
#   • Also: 2>&1 was mixing curl stderr into JSON response → use 2>/dev/null
# ═══════════════════════════════════════════════════════════════════════════════

upload_to_pixeldrain() {
    local file="$1"
    local part_name="$2"
    local api_key="${PIXELDRAIN_API_KEY:-}"

    log_info "  Pixeldrain: Uploading $(basename "$file") ($(format_size "$(get_file_size "$file")"))..."

    local max_retries="${PIXELDRAIN_MAX_RETRIES:-3}"
    local attempt=1

    local raw_filename safe_filename display_filename
    raw_filename=$(basename "$file")
    safe_filename=$(make_safe_filename "$raw_filename")
    display_filename="$raw_filename"

    log_debug "  Pixeldrain safe_filename: ${safe_filename}"

    while (( attempt <= max_retries )); do
        local upload_start upload_response http_code json_body
        upload_start=$(now_epoch)

        log_debug "  Pixeldrain attempt ${attempt}/${max_retries} (authenticated: $([[ -n "$api_key" ]] && echo yes || echo no))"

        if [[ -n "$api_key" ]]; then
            # ── PUT method with API key ────────────────────────────────────────
            # Recommended by Pixeldrain docs: curl -T file -u :KEY /api/file/
            # Using safe filename in URL to avoid emoji/special char issues
            upload_response=$(curl -s \
                --max-time "${UPLOAD_TIMEOUT:-3600}" \
                -T "$file" \
                -u ":${api_key}" \
                -w $'\n%{http_code}' \
                "https://pixeldrain.com/api/file/${safe_filename}" \
                2>/dev/null) || true
        else
            # ── POST multipart, anonymous upload (no API key) ─────────────────
            # Pixeldrain allows anonymous POST uploads; the file is not linked
            # to any user account. Files are public by default.
            # POST returns: {"success":true,"id":"abc123"} on HTTP 200
            upload_response=$(curl -s \
                --max-time "${UPLOAD_TIMEOUT:-3600}" \
                -F "file=@\"${file}\";filename=\"${display_filename//\"/}\"" \
                -w $'\n%{http_code}' \
                "https://pixeldrain.com/api/file" \
                2>/dev/null) || true
        fi

        local upload_elapsed=$(( $(now_epoch) - upload_start ))

        # -w appends HTTP code as the last line; separate it from JSON body
        http_code=$(echo "$upload_response" | tail  -1)
        json_body=$(echo "$upload_response" | head  -n -1)

        log_debug "  Pixeldrain HTTP ${http_code} body: ${json_body:0:300}"

        local file_id success_val
        file_id=$(echo "$json_body"    | jq -r '.id // empty'              2>/dev/null)
        success_val=$(echo "$json_body" | jq -r '.success // "true"'       2>/dev/null)

        if [[ -n "$file_id" ]] && [[ "$success_val" != "false" ]]; then
            local link="https://pixeldrain.com/u/${file_id}"
            local speed fsize
            fsize=$(get_file_size "$file")
            (( upload_elapsed > 0 )) && speed=$(format_size $(( fsize / upload_elapsed ))) || speed="instant"
            log_ok "  Pixeldrain: ✅ Upload complete, ${upload_elapsed}s (${speed}/s)"
            log_info "  Pixeldrain: Link → ${link}"
            PIXELDRAIN_LINKS+=("${part_name}|${link}")
            return 0
        fi

        # Log actual error from Pixeldrain for diagnosis
        local err_val err_msg
        err_val=$(echo "$json_body" | jq -r '.value   // empty' 2>/dev/null)
        err_msg=$(echo "$json_body" | jq -r '.message // empty' 2>/dev/null)
        log_warn "  Pixeldrain: attempt ${attempt}, HTTP=${http_code} error='${err_val:-?}' msg='${err_msg:-no message}'"

        # Early-exit on permanent errors (no point retrying)
        if [[ "$err_val" == "file_too_large" ]]; then
            log_error "  Pixeldrain: File exceeds size limit, cannot upload this file"
            return 1
        fi
        if [[ "$err_val" == "unauthorized" ]] && [[ -z "$api_key" ]]; then
            log_error "  Pixeldrain: Unauthorized on anonymous POST, add PIXELDRAIN_API_KEY to GitHub Secrets"
            return 1
        fi
        if [[ "$err_val" == "name_too_long" ]]; then
            log_error "  Pixeldrain: Filename too long (max 255 chars), safe_filename=${safe_filename}"
            return 1
        fi

        (( ++attempt ))
        sleep 5
    done

    log_error "  Pixeldrain: ❌ All ${max_retries} attempts failed"
    return 1
}


# ═══════════════════════════════════════════════════════════════════════════════
#  SERVICE 3: MEGA.NZ UPLOAD
#  PERMANENT encrypted cloud storage, 20GB free.
#  Uses megatools CLI: megaput (upload) + megals -e (get public link).
#  Requires: MEGA_EMAIL, MEGA_PASSWORD
# ═══════════════════════════════════════════════════════════════════════════════

_upload_to_mega_cmd() {
    local file="$1" part_name="$2" mega_email="$3" mega_pass="$4" upload_start="$5"
    local raw_basename safe_name remote_folder="/StreamRecorder" remote_file=""
    raw_basename=$(basename "$file")
    safe_name=$(make_safe_filename "$raw_basename")
    remote_file="${remote_folder}/${raw_basename}"

    local max_retries="${MEGA_MAX_RETRIES:-3}"
    local attempt=1
    while (( attempt <= max_retries )); do
        mega-logout >/dev/null 2>&1 || true
        local login_out=""
        if ! login_out=$(mega-login "$mega_email" "$mega_pass" 2>&1); then
            log_warn "  MEGA.nz: MEGAcmd login failed (${mega_email}): ${login_out:0:180}"
            mega-logout >/dev/null 2>&1 || true
            if echo "$login_out" | grep -qiE 'blocked|suspended|invalid|wrong|einvalid|eargs'; then
                return 1
            fi
            (( ++attempt ))
            sleep 10
            continue
        fi

        mega-mkdir -p "$remote_folder" >/dev/null 2>&1 || true
        local put_out="" put_ok=false
        if put_out=$(mega-put -c "$file" "${remote_folder}/" 2>&1); then
            put_ok=true
        elif echo "$put_out" | grep -qiE 'already exists|EEXIST'; then
            log_info "  MEGA.nz: File already present on remote, fetching existing export link..."
            put_ok=true
        fi

        if [[ "$put_ok" == true ]]; then
            local exp_out="" public_link="" cand=""
            for cand in "$remote_file" "${remote_folder}/${safe_name}" "/${raw_basename}"; do
                exp_out=$(mega-export -a "$cand" 2>&1) || true
                public_link=$(echo "$exp_out" | grep -oP 'https://mega\.nz/\S+' | head -1 || true)
                [[ -n "$public_link" ]] && break
            done
            mega-logout >/dev/null 2>&1 || true

            local upload_elapsed=$(( $(now_epoch) - upload_start ))
            local fsize speed
            fsize=$(get_file_size "$file")
            (( upload_elapsed > 0 )) && speed=$(format_size $(( fsize / upload_elapsed ))) || speed="instant"

            if [[ -n "$public_link" ]]; then
                log_ok "  MEGA.nz: ✅ Upload complete, ${upload_elapsed}s (${speed}/s)"
                log_info "  MEGA.nz: Link → ${public_link} (PERMANENT)"
                MEGA_LINKS+=("${part_name}|${public_link}")
                return 0
            fi
            log_warn "  MEGA.nz: Uploaded via MEGAcmd (${mega_email}) but export failed: ${exp_out:0:180}"
            return 1
        fi

        mega-logout >/dev/null 2>&1 || true
        log_warn "  MEGA.nz: MEGAcmd upload attempt ${attempt} failed (${mega_email}): ${put_out:0:180}"
        if echo "$put_out" | grep -qiE 'quota|overquota|too big|blocked|suspended|storage'; then
            return 1
        fi
        (( ++attempt ))
        sleep 10
    done
    return 1
}

upload_to_mega() {
    local file="$1"
    local part_name="$2"
    local mega_email="${MEGA_EMAIL:-}"
    local mega_pass="${MEGA_PASSWORD:-}"

    if [[ -z "$mega_email" ]] || [[ -z "$mega_pass" ]]; then
        log_warn "  MEGA.nz: Missing credentials, skipping (need MEGA_EMAIL, MEGA_PASSWORD)"
        return 1
    fi

    log_info "  MEGA.nz: Uploading $(basename "$file") ($(format_size "$(get_file_size "$file")"))..."
    local upload_start
    upload_start=$(now_epoch)

    # Prefer official MEGAcmd (handles MEGA anti-bot/Hashcash & large uploads cleanly).
    if [[ "${MEGACMD_SKIP:-false}" != "true" ]] && command -v mega-put &>/dev/null; then
        if _upload_to_mega_cmd "$file" "$part_name" "$mega_email" "$mega_pass" "$upload_start"; then
            return 0
        fi
        return 1
    fi

    # Ensure modern megatools (>= 1.12) is installed so MEGA X-Hashcash (HTTP 402) works.
    if ! command -v megaput &>/dev/null || megaput --version 2>/dev/null | grep -qE 'megatools 1\.(10|11\.0|11\.1)\b'; then
        if [[ -f "$SCRIPT_DIR/install-megatools.sh" ]]; then
            bash "$SCRIPT_DIR/install-megatools.sh" || true
        fi
        if ! command -v megaput &>/dev/null; then
            log_info "  MEGA.nz: Installing megatools..."
            sudo apt-get install -y -qq megatools 2>/dev/null || {
                log_error "  MEGA.nz: Failed to install megatools"
                return 1
            }
        fi
    fi

    # Create config file for authentication
    local mega_rc
    mega_rc=$(mktemp /tmp/megarc_XXXX)
    cat > "$mega_rc" << EOF
[Login]
Username = ${mega_email}
Password = ${mega_pass}
EOF
    chmod 600 "$mega_rc"

    # Point static megatools at the system/bundled CA bundle so storage TLS succeeds.
    if [[ -z "${MEGATOOLS_CA_BUNDLE:-}" ]]; then
        if [[ -f /etc/ssl/certs/ca-certificates.crt ]]; then
            export MEGATOOLS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt
        elif [[ -f /opt/megatools/ca-certificates.crt ]]; then
            export MEGATOOLS_CA_BUNDLE=/opt/megatools/ca-certificates.crt
        fi
    fi

    # Create remote directory; confirm it is actually a folder (trailing slash) before using it.
    local remote_dir="/Root/StreamRecorder"
    local mkdir_err="" upload_dir="/Root"
    mkdir_err=$(megamkdir --config "$mega_rc" "$remote_dir" 2>&1) || {
        if [[ -n "$mkdir_err" ]] && ! echo "$mkdir_err" | grep -qiE 'already exists|EEXIST'; then
            log_warn "  MEGA.nz: megamkdir warning (${mega_email}): ${mkdir_err}"
        fi
    }
    if megals --config "$mega_rc" "${remote_dir}/" >/dev/null 2>&1; then
        upload_dir="$remote_dir"
    fi

    # Upload the file into an existing directory (avoids megatools treating --path as a file)
    local raw_basename safe_filename remote_path
    raw_basename=$(basename "$file")
    safe_filename=$(make_safe_filename "$raw_basename")
    remote_path="${upload_dir}/${safe_filename}"

    local max_retries="${MEGA_MAX_RETRIES:-3}"
    local attempt=1

    while (( attempt <= max_retries )); do
        log_debug "  MEGA.nz: Upload attempt ${attempt}/${max_retries}"

        local mega_error="" upload_ok=false
        if mega_error=$(megaput --no-progress --config "$mega_rc" --path "$upload_dir" "$file" 2>&1); then
            upload_ok=true
        elif echo "$mega_error" | grep -qi 'already exists'; then
            log_info "  MEGA.nz: File already present on remote, fetching existing export link..."
            upload_ok=true
        fi

        if [[ "$upload_ok" == true ]]; then
            # Get public link (try megals -e and megaexport across file and folder paths)
            local export_output="" public_link="" cand_path=""
            for cand_path in "${upload_dir}/${raw_basename}" "$remote_path" "${upload_dir}/" "/Root/" "$remote_dir"; do
                export_output=$(megals --config "$mega_rc" -e "$cand_path" 2>&1) || true
                public_link=$(echo "$export_output" | grep -F "$raw_basename" | grep -oP 'https://mega\.nz/\S+' | head -1 || true)
                [[ -z "$public_link" ]] && public_link=$(echo "$export_output" | grep -oP 'https://mega\.nz/\S+' | head -1 || true)
                [[ -n "$public_link" ]] && break
                if command -v megaexport >/dev/null 2>&1; then
                    export_output=$(megaexport --config "$mega_rc" "$cand_path" 2>&1) || true
                    public_link=$(echo "$export_output" | grep -oP 'https://mega\.nz/\S+' | head -1 || true)
                    [[ -n "$public_link" ]] && break
                fi
            done

            local upload_elapsed=$(( $(now_epoch) - upload_start ))
            local fsize speed
            fsize=$(get_file_size "$file")
            (( upload_elapsed > 0 )) && speed=$(format_size $(( fsize / upload_elapsed ))) || speed="instant"

            if [[ -n "$public_link" ]]; then
                log_ok "  MEGA.nz: ✅ Upload complete, ${upload_elapsed}s (${speed}/s)"
                log_info "  MEGA.nz: Link → ${public_link} (PERMANENT)"
                MEGA_LINKS+=("${part_name}|${public_link}")
                rm -f "$mega_rc"
                return 0
            fi

            log_warn "  MEGA.nz: File uploaded to ${upload_dir} (${mega_email}) but export link unavailable: ${export_output:0:200}"
            rm -f "$mega_rc"
            return 1
        fi

        if [[ -z "$mega_error" ]]; then
            mega_error=$(megadf --config "$mega_rc" 2>&1 | tr '\n' ' ' | cut -c1-160 || echo "no output from megaput")
        fi
        log_warn "  MEGA.nz: Upload attempt ${attempt} failed (${mega_email})"
        log_warn "  MEGA.nz: Error: ${mega_error}"
        if echo "$mega_error" | grep -qiE 'quota|overquota|too big|blocked|suspended|login failed|invalid password|eaccess|eoverquota'; then
            log_warn "  MEGA.nz: Account-level error detected, failing fast so rotation can switch accounts"
            break
        fi
        (( ++attempt ))
        sleep 10
    done

    rm -f "$mega_rc"
    log_error "  MEGA.nz: ❌ All ${max_retries} attempts failed (${mega_email})"
    return 1
}

# Try uploading across rotated accounts in scripts/mega/accounts.csv and then
# fall back to the original secret credentials (if distinct) before giving up.
upload_to_mega_with_failover() {
    local file="$1"
    local part_name="$2"
    local secret_email="${MEGA_SECRET_EMAIL:-}"
    local secret_pass="${MEGA_SECRET_PASSWORD:-}"
    local tried="|"

    local total_csv=0 max_try=1 offset=0
    if [[ -f "$SCRIPT_DIR/mega-rotate.sh" ]]; then
        # shellcheck source=scripts/mega-rotate.sh
        source "$SCRIPT_DIR/mega-rotate.sh"
        total_csv=$(mega_account_count)
    fi

    if (( total_csv > 0 )); then
        max_try=$total_csv
        (( max_try > 5 )) && max_try=5
        for (( offset=0; offset<max_try; offset++ )); do
            select_mega_account "$offset" || continue
            [[ "$tried" == *"|${MEGA_EMAIL:-}|"* ]] && continue
            tried="${tried}${MEGA_EMAIL:-}|"
            if MEGA_MAX_RETRIES="${MEGA_FAILOVER_RETRIES:-2}" upload_to_mega "$file" "$part_name"; then
                return 0
            fi
            log_warn "  MEGA.nz: Account ${MEGA_EMAIL:-unknown} failed, rotating to next account..."
        done
    elif [[ -n "${MEGA_EMAIL:-}" ]] && [[ -n "${MEGA_PASSWORD:-}" ]]; then
        tried="${tried}${MEGA_EMAIL}|"
        if upload_to_mega "$file" "$part_name"; then
            return 0
        fi
    fi

    if [[ -n "$secret_email" ]] && [[ -n "$secret_pass" ]] && [[ "$tried" != *"|${secret_email}|"* ]]; then
        log_warn "  MEGA.nz: Trying fallback secret account (${secret_email})..."
        export MEGA_EMAIL="$secret_email"
        export MEGA_PASSWORD="$secret_pass"
        if upload_to_mega "$file" "$part_name"; then
            return 0
        fi
    fi

    # Final fallback: auto-provision a fresh 20 GB MEGA account when all
    # existing accounts are full or unreachable (credentials stay in-process,
    # never committed to the public repo or printed in logs).
    if [[ "${MEGA_AUTO_PROVISION:-true}" == "true" ]] && [[ -f "$SCRIPT_DIR/mega/provision_account.py" ]]; then
        log_warn "  MEGA.nz: All existing accounts failed/full — auto-provisioning a fresh MEGA account..."
        local prov_json prov_email prov_pass
        prov_json=$(mktemp /tmp/mega_prov_XXXX.json)
        if ! command -v megatools >/dev/null 2>&1 && [[ -f "$SCRIPT_DIR/install-megatools.sh" ]]; then
            bash "$SCRIPT_DIR/install-megatools.sh" >/dev/null 2>&1 || true
        fi
        if python3 "$SCRIPT_DIR/mega/provision_account.py" --out "$prov_json" >/dev/null 2>&1 && [[ -s "$prov_json" ]]; then
            prov_email=$(jq -r '.email // empty' "$prov_json" 2>/dev/null || true)
            prov_pass=$(jq -r '.password // empty' "$prov_json" 2>/dev/null || true)
            rm -f "$prov_json"
            if [[ -n "$prov_email" && -n "$prov_pass" ]]; then
                log_ok "  MEGA.nz: Provisioned new account (${prov_email}), uploading now..."
                export MEGA_EMAIL="$prov_email"
                export MEGA_PASSWORD="$prov_pass"
                if upload_to_mega "$file" "$part_name"; then
                    return 0
                fi
            fi
        else
            rm -f "$prov_json"
            log_warn "  MEGA.nz: Auto-provision failed (mail.tm or megatools reg unavailable)"
        fi
    fi

    return 1
}

# ═══════════════════════════════════════════════════════════════════════════════
#  LIVE CHAT PUBLISHING (Catbox primary + repo data/chat + Archive backup)
#
#  The dashboard replays `data/chat/<video_id>.json` from the repo CDN; the
#  archive.org `chat.json` is the permanent copy that links.txt points at.
#
#  Before 2026-10-30 only the archive copy was attempted, from whatever raw
#  dump the recorder happened to leave behind (chat_downloader's JSON array,
#  which nothing could read), and the URL was published even when the upload
#  had failed. Net effect: the Discord card said "Live Chat: ❌ Not archived"
#  and the dashboard replay was empty for every recording.
# ═══════════════════════════════════════════════════════════════════════════════

# Path of the compact chat replay, if one exists.
chat_file_path() {
    local f="${RECORD_CHAT_FILE:-}"
    [[ -n "$f" && -f "$f" && -s "$f" ]] && { echo "$f"; return 0; }
    f="${RECORD_DIR:-/tmp/stream-recorder}/chat.json"
    [[ -f "$f" && -s "$f" ]] && { echo "$f"; return 0; }
    return 1
}

chat_message_count() {
    local f
    f=$(chat_file_path) || { echo 0; return 0; }
    jq -r '(.messages // []) | length' "$f" 2>/dev/null || echo 0
}

# Publish the compact replay into the repo so the dashboard can serve it.
# Best-effort at the upload-step boundary, but never advertise a failed write.
publish_chat_to_repo() {
    local vid="${STREAM_VIDEO_ID:-}"
    if [[ ! "$vid" =~ ^[A-Za-z0-9_-]{11}$ ]]; then
        log_warn "Chat: no valid YouTube id, skipping data/chat publish"
        return 1
    fi

    local f
    if ! f=$(chat_file_path); then
        log_warn "Chat: no replay to publish (${RECORD_CHAT_REASON:-nothing captured})"
        return 1
    fi

    # The dashboard rejects malformed rows. Validate before advertising a chat
    # URL, rather than publishing a file that can never be replayed.
    if ! jq -e '
      type == "object" and (.messages | type == "array" and length > 0) and
      (.messages | all(type == "object" and
        (.t | type == "number" and . >= 0) and
        (.a | type == "string") and (.m | type == "string") and
        ((.p? // "") | type == "string") and
        ((.k? // "") | test("^(|super|member)$"))))
    ' "$f" >/dev/null 2>&1; then
        log_warn "Chat: replay is empty or malformed, not publishing"
        return 1
    fi

    # Catbox is the primary chat link. It must be uploaded before advertising
    # success, and only the compact JSON is sent there.
    local catbox_url="" local_msgs
    local_msgs=$(chat_message_count)
    if catbox_url=$(bash "$SCRIPT_DIR/catbox/upload_to_catbox.sh" "$f") \
       && { [[ -n "${CATBOX_TEST_URL:-}" ]] \
            || python3 "$SCRIPT_DIR/chat/chat_quality.py" verify-url "$catbox_url" \
                 --min-count "$local_msgs" >/dev/null 2>&1; }; then
        # Only a verified (200 + parse + full count) link is advertised (H9).
        set_env "RECORD_CHAT_CATBOX" "$catbox_url"
        set_env "RECORD_CHAT_URL" "$catbox_url"
        log_ok "Chat: uploaded to Catbox (verified ${local_msgs} messages) → primary chat link"
    else
        log_warn "Chat: Catbox upload failed/unverified; repo/Archive fallback will be used"
    fi

    # Contents API caps a file at ~100 MB and base64 inflates by 4/3; skip the
    # repo copy for absurdly long chats. Catbox remains the primary copy.
    local bytes
    bytes=$(get_file_size "$f")
    if (( bytes > 25000000 )); then
        log_warn "Chat: replay is $(format_size "$bytes"), too large for the repo API, archive.org only"
        return 1
    fi

    local payload attempt max_attempts="${GH_WRITE_MAX_ATTEMPTS:-5}" rc remote merged msgs
    payload=$(jq -c . "$f") || return 1
    # Read-merge-write from the start (H9): an existing repo replay may be
    # fuller than this capture (earlier archiver pass); union both so the
    # publish can never shrink it. Unreadable/malformed remote = refuse.
    if remote=$(github_api_read_content "data/chat/${vid}.json" 2>/dev/null) && [[ -n "$remote" ]]; then
        if ! jq -e 'type == "object" and (.messages | type == "array") and
          (.messages | all(type == "object" and (.t | type == "number" and . >= 0) and
            (.a | type == "string") and (.m | type == "string")))' <<< "$remote" >/dev/null 2>&1; then
            log_warn "Chat: existing repo replay malformed; refusing to overwrite it"
            return 1
        fi
        local remote_file merged_file
        remote_file=$(mktemp /tmp/chat_remote_XXXX.json)
        merged_file=$(mktemp /tmp/chat_merged_XXXX.json)
        printf '%s' "$remote" > "$remote_file"
        if python3 "$SCRIPT_DIR/chat/chat_quality.py" merge "$merged_file" "$f" "$remote_file" >/dev/null 2>&1; then
            payload=$(jq -c . "$merged_file") || payload=$(jq -c . "$f")
            log_info "Chat: merged with existing repo replay ($(jq '.messages | length' <<< "$payload") messages)"
        fi
        rm -f "$remote_file" "$merged_file"
    fi
    for (( attempt=1; attempt<=max_attempts; attempt++ )); do
        rc=0
        github_api_write "data/chat/${vid}.json" "$payload" \
            "Archive live chat for ${vid}" || rc=$?
        if (( rc == 0 )); then
            msgs=$(jq '.messages | length' <<< "$payload")
            log_ok "Chat: published data/chat/${vid}.json (${msgs} messages) → dashboard replay"
            set_env "RECORD_CHAT_REPO" "data/chat/${vid}.json"
            if [[ -z "${RECORD_CHAT_URL:-}" ]]; then
                set_env "RECORD_CHAT_URL" \
                    "https://raw.githubusercontent.com/${GITHUB_REPOSITORY:-realcringe313-star/Stream-Recorder}/main/data/chat/${vid}.json"
            fi
            return 0
        fi
        if (( rc != 2 )) || (( attempt == max_attempts )); then
            log_warn "Chat: repo publish failed; no dashboard chat URL was advertised"
            return 1
        fi

        # Another capture may have published messages while we were uploading.
        # Re-read and union both replays. Preserve the larger multiplicity of
        # identical rows (chat has no message ids), then restore time order.
        remote=$(github_api_read_content "data/chat/${vid}.json") || {
            log_warn "Chat: concurrent replay unreadable; refusing a stale overwrite"
            return 1
        }
        if ! jq -e 'type == "object" and (.messages | type == "array") and
          (.messages | all(type == "object" and (.t | type == "number" and . >= 0) and
            (.a | type == "string") and (.m | type == "string")))' <<< "$remote" >/dev/null 2>&1; then
            log_warn "Chat: concurrent replay is malformed; refusing to overwrite it"
            return 1
        fi
        merged=$(jq -cn --argjson local "$payload" --argjson remote "$remote" '
          def key: [.t, .a, .m, (.p // ""), (.k // "")];
          {messages: (
            [($local.messages | group_by(key))[], ($remote.messages | group_by(key))[]]
            | group_by(.[0] | key) | map(max_by(length)[]) | sort_by(.t)
          )}
        ') || return 1
        if (( $(printf '%s' "$merged" | wc -c) > 25000000 )); then
            log_warn "Chat: merged replay exceeds the repo API budget; archive.org copy unaffected"
            return 1
        fi
        payload="$merged"
        log_warn "Chat: replay changed concurrently; merged fresh messages ($attempt/$max_attempts)"
        sleep "$attempt"
    done
    return 1
}

# ═══════════════════════════════════════════════════════════════════════════════
#  SERVICE 4: ARCHIVE.ORG UPLOAD
#  PERMANENT storage, files NEVER expire. Rich metadata.
#
#  ROOT CAUSE OF PAST FAILURES:
#   • Emoji in filename () inside S3 URL → curl fails immediately (exit 3/6)
#   • Fix: strip emoji + use ASCII-only filename in the S3 URL
#   • Also: improved error logging with curl exit code decoding
# ═══════════════════════════════════════════════════════════════════════════════

upload_to_archive() {
    local file="$1"
    local part_name="$2"
    local access_key="${ARCHIVE_ACCESS_KEY:-}"
    local secret_key="${ARCHIVE_SECRET_KEY:-}"

    if [[ -z "$access_key" ]] || [[ -z "$secret_key" ]]; then
        log_warn "  Archive.org: ARCHIVE_ACCESS_KEY / ARCHIVE_SECRET_KEY not set, skipping"
        return 1
    fi

    log_info "   Archive.org: Uploading $(basename "$file") ($(format_size "$(get_file_size "$file")"))..."

    # Identifier must be alphanumeric + hyphens only (Archive.org bucket name)
    local video_id="${STREAM_VIDEO_ID:-unknown}"
    local date_str timestamp identifier
    date_str=$(TZ='Asia/Karachi' date '+%Y-%m')
    timestamp=$(date '+%s')
    identifier="tml-${date_str}-${video_id}-${timestamp}"
    identifier=$(echo "$identifier" | sed 's/[^a-zA-Z0-9_-]/-/g' | cut -c1-100)

    # Metadata
    local record_date
    record_date=$(TZ='Asia/Karachi' date '+%Y-%m-%d')

    # Safe filename for S3 URL, Archive.org S3 URL cannot contain emoji/UTF-8
    local raw_filename safe_filename
    raw_filename=$(basename "$file")
    safe_filename=$(make_safe_filename "$raw_filename")

    log_debug "  Archive.org identifier: ${identifier}"
    log_debug "  Archive.org safe_filename: ${safe_filename}"

    local max_retries="${ARCHIVE_MAX_RETRIES:-3}"
    local attempt=1

    while (( attempt <= max_retries )); do
        local upload_start response_body http_code curl_exit time_total
        upload_start=$(now_epoch)

        log_debug "  Archive.org attempt ${attempt}/${max_retries}"

        # Upload via S3-compatible API with extended timeout for large files
        response_body=$(curl -s \
            --max-time "${UPLOAD_TIMEOUT:-7200}" \
            --retry 0 \
            --location \
            -o /dev/null \
            -w '%{http_code}|%{exitcode}|%{time_total}' \
            -H "authorization: LOW ${access_key}:${secret_key}" \
            -H "x-archive-auto-make-bucket: 1" \
            -H "x-archive-meta-title: Personal Media Backup" \
            -H "x-archive-meta-creator: Media Archive Bot" \
            -H "x-archive-meta-date: ${record_date}" \
            -H "x-archive-meta-description: Personal media backup file." \
            -H "x-archive-meta-mediatype: movies" \
            -H "x-archive-meta-collection: opensource_movies" \
            -H "x-archive-meta-subject: backup;media;personal;archive" \
            -H "x-archive-meta-language: eng" \
            -H "Content-Type: video/mp4" \
            --upload-file "$file" \
            "https://s3.us.archive.org/${identifier}/${safe_filename}" \
            2>/dev/null) || response_body="000|$?|0"

        local upload_elapsed=$(( $(now_epoch) - upload_start ))
        http_code=$(echo "$response_body" | cut -d'|' -f1)
        curl_exit=$(echo "$response_body" | cut -d'|' -f2)
        time_total=$(echo "$response_body" | cut -d'|' -f3)

        log_debug "  Archive.org HTTP=${http_code} curl_exit=${curl_exit} transfer=${time_total}s"

        if [[ "$http_code" =~ ^2[0-9]{2}$ ]]; then
            local link="https://archive.org/details/${identifier}"
            local speed fsize
            fsize=$(get_file_size "$file")
            (( upload_elapsed > 0 )) && speed=$(format_size $(( fsize / upload_elapsed ))) || speed="instant"
            log_ok "  Archive.org: ✅ Upload complete, ${upload_elapsed}s (${speed}/s)"
            log_info "  Archive.org: Link → ${link} (PERMANENT)"
            ARCHIVE_LINKS+=("${part_name}|${link}|${identifier}")

            # Upload the COMPACT replay (the format the dashboard reads) and
            # only publish a URL after the server confirms the write.
            local chat_file chat_msgs
            if [[ "${ARCHIVE_SKIP_CHAT:-false}" != "true" ]] && chat_file=$(chat_file_path) && (( $(chat_message_count) > 0 )); then
                chat_msgs=$(chat_message_count)
                log_info "   Archive.org: Uploading chat.json (${chat_msgs} messages)..."
                local chat_code
                chat_code=$(curl -s -o /dev/null -w '%{http_code}' \
                    --max-time 300 --location \
                    -H "authorization: LOW ${access_key}:${secret_key}" \
                    -H "Content-Type: application/json" \
                    --upload-file "$chat_file" \
                    "https://s3.us.archive.org/${identifier}/chat.json" 2>/dev/null) || chat_code="000"
                if [[ "$chat_code" =~ ^2[0-9]{2}$ ]]; then
                    local archive_chat_url="https://archive.org/download/${identifier}/chat.json"
                    set_env "RECORD_CHAT_ARCHIVE" "$archive_chat_url"
                    if [[ -z "${RECORD_CHAT_URL:-}" ]]; then
                        set_env "RECORD_CHAT_URL" "$archive_chat_url"
                    fi
                    log_ok "  Archive.org: Chat log uploaded (${chat_msgs} messages)"
                else
                    log_warn "  Archive.org: Chat upload failed (HTTP ${chat_code}), no link published"
                fi
            else
                log_info "  Archive.org: No chat replay to upload (${RECORD_CHAT_REASON:-nothing captured})"
            fi

            return 0
        fi

        # Decode curl exit codes for actionable diagnostics
        case "$curl_exit" in
            0)  log_warn "  Archive.org: HTTP ${http_code} (attempt ${attempt}), server rejected upload" ;;
            3)  log_warn "  Archive.org: curl exit 3, bad URL (likely unsafe chars in filename '${safe_filename}')" ;;
            6)  log_warn "  Archive.org: curl exit 6, DNS failure, cannot resolve s3.us.archive.org" ;;
            7)  log_warn "  Archive.org: curl exit 7, connection refused; Archive.org may be blocking this GitHub Actions IP range" ;;
            28) log_warn "  Archive.org: curl exit 28, timed out after ${time_total}s (file may be too large for ${UPLOAD_TIMEOUT:-7200}s timeout)" ;;
            35) log_warn "  Archive.org: curl exit 35, SSL handshake failed" ;;
            *)  log_warn "  Archive.org: curl exit ${curl_exit} / HTTP ${http_code} (attempt ${attempt})" ;;
        esac

        (( ++attempt ))
        sleep 15
    done

    log_error "  Archive.org: ❌ All ${max_retries} attempts failed"
    log_info   "  Archive.org: If exit 7, Archive.org is blocking GitHub Actions IPs. This is a known issue."
    log_info   "  Archive.org: Add secret ARCHIVE_SKIP=true to skip Archive.org uploading until this is resolved."
    return 1
}


# ═══════════════════════════════════════════════════════════════════════════════
#  SERVICE 5: 0807.ST UPLOAD  (API: https://0807.st/api, owner-pasted 2026-10-14)
#  Direct hotlink URLs, expiry=0 (never auto-delete), maxdl=0.
#
#  Anonymous uploads: 2 GB per POST, 10 GB chunked, rate-limited, and every
#  request that creates an upload must carry a proof-of-work (scripts/
#  st0807_pow.py solves GET /pow → {id, ts, bits, sig, ttl}). Partner token
#  ST0807_TOKEN (Authorization: Bearer) skips the PoW and the rate limit and
#  lifts the cap to 50 GB.
#
#  WHY LARGE ANONYMOUS FILES GO CHUNKED (2026-10-14): of 18 recordings only the
#  two smallest (8 MB, 92 MB) ever landed on 0807.st; all 16 files ≥ 255 MB
#  failed on every attempt since 09-02. The anonymous POST cap is 2 GB, so
#  size itself is not the reason. The PoW challenge has a ttl, and a simple
#  multipart POST can only be validated once the whole body has streamed in —
#  for a 500 MB file that is well after the proof was issued. The chunked flow
#  attaches the proof to /upload/init (a tiny JSON request, validated at
#  once); the 16 MB chunks and /upload/finish carry no proof. So: anonymous
#  files above ST0807_ANON_SIMPLE_LIMIT (32 MB) always go chunked, and the
#  simple POST sends the pow_* fields BEFORE the file part.
# ═══════════════════════════════════════════════════════════════════════════════

# Honest browser-shaped UA on EVERY 0807.st call — the PoW fetch already
# needed it (urllib's default UA was filtered, 2026-09-02); curl's default
# "curl/8.x" on /upload is the same class of filter target.
ST0807_UA="${ST0807_UA:-Mozilla/5.0 (X11; Linux x86_64; Stream-Recorder bot; +github.com/realcringe313-star/Stream-Recorder)}"
ST0807_CHUNK_SIZE="${ST0807_CHUNK_SIZE:-16777216}"     # 16 MB, the API maximum

_st0807_auth_args() {
    local token="${ST0807_TOKEN:-}"
    if [[ -n "$token" ]]; then
        printf -- '-H\nAuthorization: Bearer %s\n' "$token"
    fi
}

_st0807_pow_json() {
    # stderr stays VISIBLE in the run log (2026-09-02: PoW silently died for
    # a week because failures were swallowed with 2>/dev/null)
    python3 "$SCRIPT_DIR/st0807_pow.py" || true
}

_st0807_parse_url() {
    local body="$1"
    echo "$body" | jq -r '.url // empty' 2>/dev/null
}

# Does an upload response look like a size/limit rejection? A 413 on the
# simple POST will not change on retry — escalate to the chunked endpoints.
_st0807_size_rejected() {
    local http_code="$1" body="$2"
    [[ "$http_code" == "413" ]] && return 0
    grep -qiE 'too large|file size|size limit|max(imum)? (file )?size|exceeds' <<< "$body"
}

_st0807_report_failure() {   # $1 stage, $2 http code, $3 body, $4 fsize
    local stage="$1" code="$2" body="$3" fsize="$4"
    local excerpt="${body:0:200}"
    excerpt="${excerpt//$'\n'/ }"
    log_warn "  0807.st: ${stage} failed — HTTP ${code:-000}, $(format_size "$fsize"), body: ${excerpt:-<empty>}"
    append_summary "- ⚠️ 0807.st ${stage} failed — HTTP ${code:-000}, $(format_size "$fsize"), token=$([[ -n "${ST0807_TOKEN:-}" ]] && echo yes || echo no): \`${excerpt:-<empty>}\`"
}

# Anonymous requests are rate-limited; a 429 means wait, not hammer.
_st0807_rate_limit_pause() {
    local secs="${ST0807_RATE_LIMIT_SLEEP:-60}"
    log_warn "  0807.st: rate limited (429), pausing ${secs}s before the next attempt"
    sleep "$secs"
}

# curl wrapper: prints "<body>\n<http_code>" semantics split into two globals.
# $@ = curl args (URL included). Sets ST0807_HTTP and ST0807_BODY.
ST0807_HTTP=""; ST0807_BODY=""
_st0807_curl() {
    local raw
    raw=$(curl -s -A "$ST0807_UA" -w $'\n%{http_code}' "$@" 2>/dev/null) || true
    if [[ "$raw" == *$'\n'* ]]; then
        ST0807_HTTP="${raw##*$'\n'}"
        ST0807_BODY="${raw%$'\n'*}"
    else
        ST0807_HTTP=""
        ST0807_BODY="$raw"
    fi
}

upload_to_dropdrive() {
    local file="$1"
    local part_name="$2"
    local fsize
    fsize=$(get_file_size "$file")
    log_info "  DropDrive: Uploading $(basename "$file") ($(format_size "$fsize"))..."

    local output
    output=$(python3 "$SCRIPT_DIR/dropdrive_upload.py" "$file" "$part_name" 2>&1)
    local rc=$?
    local link
    link=$(echo "$output" | grep -oE 'https://dropdrive\.rip/d/[a-zA-Z0-9_-]+' | tail -1)

    if [[ -n "$link" ]]; then
        log_ok "  DropDrive: ✅ Upload complete!"
        log_info "  DropDrive: Link → ${link}"
        ST0807_LINKS+=("${part_name}|${link}")
        return 0
    else
        log_warn "  DropDrive: Upload failed (rc=$rc): ${output:0:200}"
        return 1
    fi
}

upload_to_st0807() {
    upload_to_dropdrive "$@"
}

# Chunked flow: POST /upload/init (JSON, carries the PoW when anonymous) →
# POST /upload/chunk?id=&offset= (raw bytes, ≤16 MB each, each verified and
# retried) → POST /upload/finish (JSON) which answers like a simple upload.
# Prints the finish body, or a JSON error {error, http, body, offset?}.
_st0807_chunked_upload() {
    local file="$1"
    local token="$2"
    local fsize name mime upload_id
    fsize=$(get_file_size "$file")
    name=$(make_safe_filename "$(basename "$file")")
    mime="video/mp4"

    local -a hdr=()
    [[ -n "$token" ]] && hdr+=(-H "Authorization: Bearer ${token}")

    local init_json
    init_json=$(jq -n --arg name "$name" --argjson size "$fsize" --arg mime "$mime" \
        '{name:$name, size:$size, mime:$mime, maxdl:"0", vanity:""}')

    if [[ -z "$token" ]]; then
        local pow
        pow=$(_st0807_pow_json)
        if [[ -z "$pow" ]] || ! echo "$pow" | jq -e '.pow_nonce' >/dev/null 2>&1; then
            echo '{"error":"pow_failed"}'
            return 1
        fi
        init_json=$(echo "$init_json" "$pow" | jq -s '.[0] + {
            pow_id: .[1].pow_id, pow_ts: .[1].pow_ts, pow_bits: .[1].pow_bits,
            pow_sig: .[1].pow_sig, pow_nonce: .[1].pow_nonce
        }')
    fi

    _st0807_curl --max-time 60 "${hdr[@]}" -H "Content-Type: application/json" \
        -d "$init_json" "https://0807.st/upload/init"
    upload_id=$(echo "$ST0807_BODY" | jq -r '.uploadId // .id // empty' 2>/dev/null)
    if [[ -z "$upload_id" ]]; then
        jq -cn --arg http "${ST0807_HTTP:-000}" --arg body "${ST0807_BODY:0:200}" '{error:"init_failed", http:$http, body:$body}'
        return 1
    fi

    local chunk_size="$ST0807_CHUNK_SIZE"
    local total_chunks=$(( (fsize + chunk_size - 1) / chunk_size ))
    local offset=0 n=0
    log_info "  0807.st: upload id ${upload_id}, ${total_chunks} chunk(s) of $(format_size "$chunk_size")" >&2
    while (( offset < fsize )); do
        local chunk
        chunk=$(mktemp /tmp/st0807_chunk_XXXX)
        # offset is always a multiple of chunk_size, so a block-sized dd is
        # exact (the last block is naturally short). The old bs=1 copy issued
        # one syscall per byte — minutes per chunk.
        if ! dd if="$file" of="$chunk" bs="$chunk_size" skip=$(( offset / chunk_size )) count=1 iflag=fullblock status=none 2>/dev/null; then
            rm -f "$chunk"
            jq -cn --argjson offset "$offset" '{error:"chunk_read_failed", offset:$offset, http:"000"}'
            return 1
        fi
        local this
        this=$(get_file_size "$chunk")

        local try=1 sent=false
        while (( try <= 3 )); do
            _st0807_curl --max-time "${UPLOAD_TIMEOUT:-3600}" "${hdr[@]}" \
                -H "Content-Type: application/octet-stream" \
                --data-binary @"$chunk" \
                "https://0807.st/upload/chunk?id=${upload_id}&offset=${offset}"
            if [[ "$ST0807_HTTP" =~ ^2[0-9][0-9]$ ]]; then sent=true; break; fi
            log_warn "  0807.st: chunk $((n + 1))/${total_chunks} (offset ${offset}) failed — HTTP ${ST0807_HTTP:-000}: ${ST0807_BODY:0:120} (try ${try}/3)" >&2
            if [[ "$ST0807_HTTP" == "429" ]]; then _st0807_rate_limit_pause >&2; else sleep "${ST0807_RETRY_SLEEP:-5}"; fi
            (( ++try ))
        done
        rm -f "$chunk"
        if [[ "$sent" != true ]]; then
            jq -cn --arg http "${ST0807_HTTP:-000}" --arg body "${ST0807_BODY:0:200}" --argjson offset "$offset" \
                '{error:"chunk_failed", offset:$offset, http:$http, body:$body}'
            return 1
        fi
        offset=$(( offset + this ))
        (( ++n ))
        if (( n % 8 == 0 || n == total_chunks )); then
            log_info "  0807.st: ${n}/${total_chunks} chunks sent ($(format_size "$offset"))" >&2
        fi
    done

    local finish_json
    finish_json=$(jq -n --arg id "$upload_id" '{id:$id, expiry:"0", maxdl:"0", password:"", vanity:""}')
    _st0807_curl --max-time 120 "${hdr[@]}" -H "Content-Type: application/json" \
        -d "$finish_json" "https://0807.st/upload/finish"
    if [[ -n "$(echo "$ST0807_BODY" | jq -r '.url // empty' 2>/dev/null)" ]]; then
        echo "$ST0807_BODY"
    else
        jq -cn --arg http "${ST0807_HTTP:-000}" --arg body "${ST0807_BODY:0:200}" '{error:"finish_failed", http:$http, body:$body}'
        return 1
    fi
}

# ═══════════════════════════════════════════════════════════════════════════════
#  SERVICE 6: VIKINGFILE UPLOAD
#  https://vikingfile.com/api — anonymous (empty user) or VIKINGFILE_USER hash.
#  Multipart: get-upload-url → PUT parts → complete-upload.
#  Legacy single-POST fallback for smaller files / if multipart fails.
# ═══════════════════════════════════════════════════════════════════════════════

upload_to_vikingfile() {
    local file="$1"
    local part_name="$2"
    local user="${VIKINGFILE_USER:-}"
    local fsize
    fsize=$(get_file_size "$file")
    local safe_name
    safe_name=$(make_safe_filename "$(basename "$file")")

    log_info "  VikingFile: Uploading $(basename "$file") ($(format_size "$fsize"))..."

    local max_retries="${VIKINGFILE_MAX_RETRIES:-3}"
    local attempt=1

    while (( attempt <= max_retries )); do
        local upload_start link
        upload_start=$(now_epoch)
        log_debug "  VikingFile attempt ${attempt}/${max_retries}"

        link=$(_vikingfile_multipart "$file" "$safe_name" "$user" "$fsize") || true
        if [[ -z "$link" ]]; then
            link=$(_vikingfile_legacy "$file" "$safe_name" "$user") || true
        fi

        local upload_elapsed=$(( $(now_epoch) - upload_start ))
        if [[ -n "$link" ]]; then
            local speed
            (( upload_elapsed > 0 )) && speed=$(format_size $(( fsize / upload_elapsed ))) || speed="instant"
            log_ok "  VikingFile: ✅ Upload complete, ${upload_elapsed}s (${speed}/s)"
            log_info "  VikingFile: Link → ${link}"
            VIKINGFILE_LINKS+=("${part_name}|${link}")
            return 0
        fi

        log_warn "  VikingFile: attempt ${attempt} failed"
        (( ++attempt ))
        sleep 5
    done

    log_error "  VikingFile: ❌ All ${max_retries} attempts failed"
    return 1
}

_vikingfile_multipart() {
    local file="$1" name="$2" user="$3" fsize="$4"
    local meta
    meta=$(curl -s --max-time 30 -X POST "https://vikingfile.com/api/get-upload-url" \
        -F "size=${fsize}" 2>/dev/null) || return 1

    local upload_id key part_size nparts
    upload_id=$(echo "$meta" | jq -r '.uploadId // empty' 2>/dev/null)
    key=$(echo "$meta" | jq -r '.key // empty' 2>/dev/null)
    part_size=$(echo "$meta" | jq -r '.partSize // 1073741824' 2>/dev/null)
    nparts=$(echo "$meta" | jq -r '.numberParts // 0' 2>/dev/null)
    [[ -z "$upload_id" || -z "$key" || "$nparts" -lt 1 ]] && return 1

    local -a etags=()
    local i=0
    while (( i < nparts )); do
        local url
        url=$(echo "$meta" | jq -r ".urls[$i] // empty" 2>/dev/null)
        [[ -z "$url" ]] && return 1
        local offset=$(( i * part_size ))
        local this=$part_size
        (( offset + this > fsize )) && this=$(( fsize - offset ))
        local part
        part=$(mktemp /tmp/viking_part_XXXX)
        _slice_file "$file" "$part" "$offset" "$this"
        local headers etag
        headers=$(mktemp /tmp/viking_hdr_XXXX)
        curl -s --max-time "${UPLOAD_TIMEOUT:-3600}" -D "$headers" -o /dev/null \
            -X PUT --data-binary @"$part" "$url" >/dev/null 2>&1 || true
        etag=$(grep -i '^etag:' "$headers" | head -1 | sed 's/[Ee][Tt][Aa][Gg]:[[:space:]]*//' | tr -d '\r"' | awk '{print $1}')
        rm -f "$part" "$headers"
        [[ -z "$etag" ]] && return 1
        etags+=("$etag")
        (( ++i ))
    done

    local -a form=(-F "key=${key}" -F "uploadId=${upload_id}" -F "name=${name}" -F "user=${user}")
    local idx=0
    for etag in "${etags[@]}"; do
        form+=(-F "parts[${idx}][PartNumber]=$(( idx + 1 ))")
        form+=(-F "parts[${idx}][ETag]=${etag}")
        (( ++idx ))
    done

    local complete url
    complete=$(curl -s --max-time 120 -X POST "https://vikingfile.com/api/complete-upload" \
        "${form[@]}" 2>/dev/null) || return 1
    url=$(echo "$complete" | jq -r '.url // empty' 2>/dev/null)
    [[ -n "$url" ]] && echo "$url"
}

_vikingfile_legacy() {
    local file="$1" name="$2" user="$3"
    local server
    server=$(curl -s --max-time 20 "https://vikingfile.com/api/get-server" | jq -r '.server // empty' 2>/dev/null)
    [[ -z "$server" ]] && server="https://upload.vikingfile.com"
    local resp url
    resp=$(curl -s --max-time "${UPLOAD_TIMEOUT:-3600}" \
        -F "file=@\"${file}\";filename=\"${name//\"/}\"" \
        -F "user=${user}" \
        "$server" 2>/dev/null) || return 1
    url=$(echo "$resp" | jq -r '.url // empty' 2>/dev/null)
    [[ -n "$url" ]] && echo "$url"
}

# ═══════════════════════════════════════════════════════════════════════════════
#  THUMBNAIL → CLOUD (not stored in git repo)
#  1) MEGA, permanent copy in YOUR account (/Root/TheMuslimLantern/thumbnails/)
#  2) Archive.org image, hotlink URL for dashboard (works when YouTube thumb dies)
#  3) Gofile direct, fallback display URL
#  Pixeldrain skipped by default (GitHub Actions datacenter IPs are often blocked)
# ═══════════════════════════════════════════════════════════════════════════════

upload_thumbnail_to_archive() {
    local thumb_file="$1"
    local access_key="${ARCHIVE_ACCESS_KEY:-}"
    local secret_key="${ARCHIVE_SECRET_KEY:-}"
    [[ -z "$access_key" || -z "$secret_key" ]] && return 1

    local video_id="${STREAM_VIDEO_ID:-unknown}"
    local identifier="tml-thumb-${video_id}"
    identifier=$(echo "$identifier" | sed 's/[^a-zA-Z0-9_-]/-/g' | cut -c1-80)
    local safe_name="thumbnail_${video_id}.jpg"

    local http_code
    http_code=$(curl -s --max-time 180 -o /dev/null -w '%{http_code}' \
        -H "authorization: LOW ${access_key}:${secret_key}" \
        -H "x-archive-auto-make-bucket: 1" \
        -H "x-archive-meta-title: The Muslim Lantern Thumbnail ${video_id}" \
        -H "x-archive-meta-mediatype: image" \
        -H "x-archive-meta-collection: opensource_image" \
        -H "Content-Type: image/jpeg" \
        --upload-file "$thumb_file" \
        "https://s3.us.archive.org/${identifier}/${safe_name}" 2>/dev/null) || http_code="000"

    if [[ "$http_code" =~ ^2[0-9]{2}$ ]]; then
        THUMBNAIL_CLOUD_URL="https://archive.org/download/${identifier}/${safe_name}"
        set_env "THUMBNAIL_CLOUD_URL" "$THUMBNAIL_CLOUD_URL"
        set_env "STREAM_THUMBNAIL" "$THUMBNAIL_CLOUD_URL"
        log_ok "Thumbnail on Archive.org (dashboard image) → ${THUMBNAIL_CLOUD_URL}"
        return 0
    fi
    return 1
}

upload_thumbnail_to_mega() {
    local thumb_file="$1"
    local mega_email="${MEGA_EMAIL:-}"
    local mega_pass="${MEGA_PASSWORD:-}"
    [[ -z "$mega_email" || -z "$mega_pass" ]] && return 1

    if ! command -v megaput &>/dev/null; then
        sudo apt-get install -y -qq megatools 2>/dev/null || return 1
    fi

    local video_id="${STREAM_VIDEO_ID:-unknown}"
    local mega_rc
    mega_rc=$(mktemp /tmp/megarc_thumb_XXXX)
    cat > "$mega_rc" << EOF
[Login]
Username = ${mega_email}
Password = ${mega_pass}
EOF
    chmod 600 "$mega_rc"

    local remote_dir="/Root/TheMuslimLantern/thumbnails"
    local remote_name="tml_${video_id}.jpg"
    megamkdir --config "$mega_rc" "$remote_dir" 2>/dev/null || true

    local staged_thumb="/tmp/${remote_name}"
    cp "$thumb_file" "$staged_thumb" 2>/dev/null || return 1
    if megaput --config "$mega_rc" --path "${remote_dir}/" "$staged_thumb" 2>/dev/null; then
        rm -f "$staged_thumb"
        local export_output public_link
        export_output=$(megals --config "$mega_rc" -e "${remote_dir}/${remote_name}" 2>/dev/null) || true
        public_link=$(echo "$export_output" | grep -oP 'https://mega\.nz/\S+' | head -1)
        rm -f "$mega_rc"
        if [[ -n "$public_link" ]]; then
            THUMBNAIL_MEGA_URL="$public_link"
            set_env "THUMBNAIL_MEGA_URL" "$THUMBNAIL_MEGA_URL"
            log_ok "Thumbnail saved on MEGA (your account) → ${THUMBNAIL_MEGA_URL}"
            return 0
        fi
        log_ok "Thumbnail uploaded to MEGA at ${remote_dir}/${remote_name} (export link pending)"
        return 0
    fi
    rm -f "$mega_rc"
    return 1
}

upload_thumbnail_to_cloud() {
    local thumb_file="${1:-}"
    [[ -z "$thumb_file" || ! -s "$thumb_file" ]] && thumb_file="${LOCAL_THUMBNAIL_PATH:-}"
    [[ -z "$thumb_file" || ! -s "$thumb_file" ]] && thumb_file="${RECORD_DIR:-/tmp/stream-recorder}/stream_thumbnail.jpg"
    if [[ ! -s "$thumb_file" ]]; then
        log_warn "No local thumbnail to upload for dashboard"
        return 1
    fi

    log_step "Uploading thumbnail to cloud (MEGA account + dashboard hotlink)..."

    upload_thumbnail_to_mega "$thumb_file" || log_warn "MEGA thumbnail upload failed"

    upload_thumbnail_to_archive "$thumb_file" || log_warn "Archive thumbnail upload failed, trying Gofile..."

    if [[ -z "${THUMBNAIL_CLOUD_URL:-}" ]]; then
        # Gofile thumbnail via the same 2026 account+token flow as videos.
        local gf_token gf_response gf_page
        gf_token=$(_gofile_token) || gf_token=""
        if [[ -n "$gf_token" ]]; then
            gf_response=$(curl -s --max-time 120 \
                -H "Authorization: Bearer ${gf_token}" \
                -F "file=@\"${thumb_file}\"" \
                "https://upload.gofile.io/uploadfile" 2>/dev/null) || true
            gf_page=$(echo "$gf_response" | jq -r '.data.downloadPage // empty' 2>/dev/null)
            if [[ -n "$gf_page" ]]; then
                THUMBNAIL_CLOUD_URL="$gf_page"
                set_env "THUMBNAIL_CLOUD_URL" "$THUMBNAIL_CLOUD_URL"
                set_env "STREAM_THUMBNAIL" "$THUMBNAIL_CLOUD_URL"
                log_ok "Thumbnail display URL (Gofile) → ${THUMBNAIL_CLOUD_URL}"
            fi
        fi
    fi

    if [[ "${PIXELDRAIN_SKIP_THUMBNAIL:-true}" != "true" && -z "${THUMBNAIL_CLOUD_URL:-}" ]]; then
        log_info "Trying Pixeldrain for thumbnail (may fail: datacenter IP block on GitHub Actions)..."
        local api_key="${PIXELDRAIN_API_KEY:-}"
        local upload_response http_code json_body file_id
        upload_response=$(curl -s --max-time 120 \
            ${api_key:+-H "Authorization: Bearer ${api_key}"} \
            -F "file=@\"${thumb_file}\";filename=stream_thumbnail.jpg" \
            -w $'\n%{http_code}' \
            "https://pixeldrain.com/api/file" 2>/dev/null) || true
        http_code=$(echo "$upload_response" | tail -1)
        json_body=$(echo "$upload_response" | head -n -1)
        file_id=$(echo "$json_body" | jq -r '.id // empty' 2>/dev/null)
        if [[ -n "$file_id" ]] && [[ "$http_code" =~ ^2 ]]; then
            THUMBNAIL_CLOUD_URL="https://pixeldrain.com/api/file/${file_id}"
            set_env "THUMBNAIL_CLOUD_URL" "$THUMBNAIL_CLOUD_URL"
            set_env "STREAM_THUMBNAIL" "$THUMBNAIL_CLOUD_URL"
            log_ok "Thumbnail on Pixeldrain → ${THUMBNAIL_CLOUD_URL}"
        else
            log_warn "Pixeldrain blocked or failed (common on GitHub Actions IPs). Use MEGA + Archive."
        fi
    fi

    if [[ -n "${THUMBNAIL_MEGA_URL:-}" || -n "${THUMBNAIL_CLOUD_URL:-}" ]]; then
        return 0
    fi
    log_warn "Thumbnail cloud upload incomplete, dashboard may fall back to YouTube image"
    return 1
}

# C6: upload success is per part, not an aggregate counter. Every part needs
# at least one verified permanent copy (Archive details link from a 2xx
# upload, or an exported MEGA link); temporary hosts alone are degraded.
_permanent_link_count() {
    local n=0 entry
    for entry in "${ARCHIVE_LINKS[@]}"; do
        [[ "$entry" =~ \|https://archive[.]org/details/ ]] && (( ++n ))
    done
    for entry in "${MEGA_LINKS[@]}"; do
        [[ "$entry" =~ \|https://mega[.]nz/ ]] && (( ++n ))
    done
    echo "$n"
}

_join_links() {
    local _ifs="$IFS"; IFS=';'; echo "$*"; IFS="$_ifs"
}

# Checkpoint verified links to GITHUB_ENV immediately, so a later service
# hanging, timing out, or failing the degraded gate cannot lose links that
# already landed. Last value wins in GITHUB_ENV.
# H10: persist a provisional index entry as soon as a verified permanent
# (Archive/MEGA) copy exists, refreshed after each host, so a job killed
# during later uploads still leaves the night visible to repair/health.
# Best-effort: a failed provisional write never fails the upload; the final
# update-stats write (index_status=complete) remains authoritative.
_INDEX_PROVISIONAL_SIG=""
_persist_provisional_index() {
    [[ "${PERMANENT_UPLOAD_REQUIRED:-true}" == "false" ]] && return 0
    [[ -z "${STREAM_VIDEO_ID:-}" ]] && return 0
    (( $(_permanent_link_count) > 0 )) || return 0
    local sig
    sig="$(_join_links "${GOFILE_LINKS[@]}")|$(_join_links "${PIXELDRAIN_LINKS[@]}")|$(_join_links "${ARCHIVE_LINKS[@]}")|$(_join_links "${MEGA_LINKS[@]}")|$(_join_links "${ST0807_LINKS[@]}")|$(_join_links "${VIKINGFILE_LINKS[@]}")"
    [[ "$sig" == "$_INDEX_PROVISIONAL_SIG" ]] && return 0
    if ( INDEX_STATUS=provisional; export INDEX_STATUS
         source "$SCRIPT_DIR/update-stats.sh"
         update_recordings_json ) >/dev/null 2>&1; then
        _INDEX_PROVISIONAL_SIG="$sig"
        log_ok "Provisional index entry persisted (first verified permanent copy)"
    else
        log_warn "Provisional index write failed; final index update will retry"
    fi
}

_checkpoint_upload_links() {
    local expected="${1:-0}"
    set_env "GOFILE_LINKS"         "$(_join_links "${GOFILE_LINKS[@]}")"
    set_env "PIXELDRAIN_LINKS"     "$(_join_links "${PIXELDRAIN_LINKS[@]}")"
    set_env "ARCHIVE_LINKS"        "$(_join_links "${ARCHIVE_LINKS[@]}")"
    set_env "MEGA_LINKS"           "$(_join_links "${MEGA_LINKS[@]}")"
    set_env "ST0807_LINKS"         "$(_join_links "${ST0807_LINKS[@]}")"
    set_env "VIKINGFILE_LINKS"     "$(_join_links "${VIKINGFILE_LINKS[@]}")"
    set_env "UPLOAD_SUCCESS_COUNT" "$UPLOAD_SUCCESS_COUNT"
    set_env "UPLOAD_EXPECTED_COUNT" "$expected"
    set_env "UPLOAD_TOTAL_SERVICES" "$UPLOAD_TOTAL_SERVICES"
    _persist_provisional_index
}

upload_to_clouds() {
    log_header "MULTI-CLOUD REDUNDANCY UPLOAD"

    UPLOAD_START_TIME=$(now_epoch)

    # WARP is only needed to get past YouTube. Upload hosts (Gofile proven
    # 2026-11-23) reject or drop Cloudflare WARP egress, so leave the tunnel
    # before uploading. UPLOAD_VIA_WARP=true keeps it up.
    if [[ "${UPLOAD_VIA_WARP:-false}" != "true" ]] && command -v warp-cli >/dev/null 2>&1; then
        if warp-cli --accept-tos status 2>/dev/null | grep -qi 'connected' \
           && ! warp-cli --accept-tos status 2>/dev/null | grep -qi 'disconnected'; then
            warp-cli --accept-tos disconnect >/dev/null 2>&1 || true
            sleep 2
            log_info "WARP disconnected for uploads (direct runner IP: $(curl -4 -s --max-time 10 https://api.ipify.org 2>/dev/null || echo '?'))"
        fi
    fi

    local files_list="${PROCESSED_FILES_LIST:-}"
    if [[ -z "$files_list" ]]; then
        log_error "No processed files to upload (PROCESSED_FILES_LIST not set)"
        return 1
    fi

    IFS='|' read -ra FILES <<< "$files_list"
    local total_files=${#FILES[@]}

    # ── MEGA Account Rotation ──
    # Preserve explicit secret credentials before mega-rotate selects a CSV account.
    MEGA_SECRET_EMAIL="${MEGA_SECRET_EMAIL:-${MEGA_EMAIL:-}}"
    MEGA_SECRET_PASSWORD="${MEGA_SECRET_PASSWORD:-${MEGA_PASSWORD:-}}"
    export MEGA_SECRET_EMAIL MEGA_SECRET_PASSWORD

    # Source the rotation script to auto-select MEGA credentials from accounts.csv
    if [[ "${MEGA_SKIP:-false}" != "true" ]]; then
        if [[ -f "$SCRIPT_DIR/mega-rotate.sh" ]]; then
            source "$SCRIPT_DIR/mega-rotate.sh"
            select_mega_account || true
        fi
    fi

    # Count active services dynamically
    local active_services=0
    [[ "${GOFILE_SKIP:-false}" != "true" ]] && (( ++active_services ))
    [[ "${PIXELDRAIN_SKIP:-false}" != "true" ]] && (( ++active_services ))
    [[ "${MEGA_SKIP:-false}" != "true" ]] && [[ -n "${MEGA_EMAIL:-}" || -n "${MEGA_SECRET_EMAIL:-}" ]] && (( ++active_services ))
    [[ "${ARCHIVE_SKIP:-false}" != "true" ]] && [[ -n "${ARCHIVE_ACCESS_KEY:-}" ]] && (( ++active_services ))
    [[ "${ST0807_SKIP:-false}" != "true" ]] && (( ++active_services ))
    [[ "${VIKINGFILE_SKIP:-false}" != "true" ]] && (( ++active_services ))
    UPLOAD_TOTAL_SERVICES=$active_services

    log_info "Files to upload: ${total_files}"
    log_info "Active services: ${active_services}"
    log_info "Upload started : $(now_pkt)"

    local total_size=0
    for f in "${FILES[@]}"; do
        [[ -f "$f" ]] && total_size=$(( total_size + $(get_file_size "$f") ))
    done
    log_info "Total size: $(format_size "$total_size")"

    local file_num=0
    local expected_total_uploads=0
    local degraded_parts=()
    set_env "UPLOAD_DEGRADED" "false"
    set_env "UPLOAD_PERMANENT_OK" "false"
    for f in "${FILES[@]}"; do
        (( ++file_num ))
        if [[ ! -f "$f" ]]; then
            log_error "File not found: $f, part ${file_num} has no permanent copy"
            degraded_parts+=("part${file_num}:missing_file")
            continue
        fi

        log_separator
        local part_name

        # HD-only pipeline (compressed/480p variant removed)
        if (( total_files <= 2 )); then
            part_name="HD"
        else
            part_name="Part${file_num}"
        fi

        log_step "Uploading ${part_name} of ${total_files}: $(basename "$f")"
        log_separator

        local svc_success=0
        local permanent_before
        permanent_before=$(_permanent_link_count)

        # ── 1. Gofile (HD only) ──
        if [[ "${GOFILE_SKIP:-false}" != "true" ]]; then
            (( ++expected_total_uploads ))
            if upload_to_gofile "$f" "$part_name"; then
                (( ++svc_success ))
            else
                log_warn "  Gofile: First attempt failed, retrying after 10s..."
                sleep 10
                if upload_to_gofile "$f" "$part_name"; then
                    (( ++svc_success ))
                fi
            fi
        else
            log_info "  Gofile: Skipped (GOFILE_SKIP=true)"
        fi

        _checkpoint_upload_links "$expected_total_uploads"

        # ── 2. Pixeldrain (HD only) ──
        if [[ "${PIXELDRAIN_SKIP:-false}" != "true" ]]; then
            (( ++expected_total_uploads ))
            if upload_to_pixeldrain "$f" "$part_name"; then
                (( ++svc_success ))
            else
                log_warn "  Pixeldrain: First attempt failed, retrying after 10s..."
                sleep 10
                if upload_to_pixeldrain "$f" "$part_name"; then
                    (( ++svc_success ))
                fi
            fi
        else
            log_info "  Pixeldrain: Skipped (PIXELDRAIN_SKIP=true)"
        fi

        _checkpoint_upload_links "$expected_total_uploads"

        # ── 3. Archive.org (HD) ──
        if [[ "${ARCHIVE_SKIP:-false}" != "true" ]]; then
            (( ++expected_total_uploads ))
            if upload_to_archive "$f" "$part_name"; then
                (( ++svc_success ))
            else
                log_warn "  Archive.org: First attempt failed, retrying after 10s..."
                sleep 10
                if upload_to_archive "$f" "$part_name"; then
                    (( ++svc_success ))
                fi
            fi
        else
            log_info "  Archive.org: Skipped (ARCHIVE_SKIP=true)"
        fi

        _checkpoint_upload_links "$expected_total_uploads"

        # ── 4. MEGA.nz (HD) ──
        if [[ "${MEGA_SKIP:-false}" != "true" ]] && [[ -n "${MEGA_EMAIL:-}" || -n "${MEGA_SECRET_EMAIL:-}" ]]; then
            (( ++expected_total_uploads ))
            if upload_to_mega_with_failover "$f" "$part_name"; then
                (( ++svc_success ))
            fi
        elif [[ "${MEGA_SKIP:-false}" == "true" ]]; then
            log_info "  MEGA.nz: Skipped (MEGA_SKIP=true)"
        else
            log_info "  MEGA.nz: Skipped (no credentials)" 
        fi

        _checkpoint_upload_links "$expected_total_uploads"

        # ── 5. DropDrive (HD) [formerly 0807.st] ──
        if [[ "${DROPDRIVE_SKIP:-false}" != "true" && "${ST0807_SKIP:-false}" != "true" ]]; then
            (( ++expected_total_uploads ))
            if upload_to_dropdrive "$f" "$part_name"; then
                (( ++svc_success ))
            else
                log_warn "  DropDrive: First attempt failed, retrying after 10s..."
                sleep 10
                if upload_to_dropdrive "$f" "$part_name"; then
                    (( ++svc_success ))
                fi
            fi
        else
            log_info "  DropDrive: Skipped (DROPDRIVE_SKIP=true)"
        fi

        _checkpoint_upload_links "$expected_total_uploads"

        # ── 6. VikingFile (HD) ──
        if [[ "${VIKINGFILE_SKIP:-false}" != "true" ]]; then
            (( ++expected_total_uploads ))
            if upload_to_vikingfile "$f" "$part_name"; then
                (( ++svc_success ))
            else
                log_warn "  VikingFile: First attempt failed, retrying after 10s..."
                sleep 10
                if upload_to_vikingfile "$f" "$part_name"; then
                    (( ++svc_success ))
                fi
            fi
        else
            log_info "  VikingFile: Skipped (VIKINGFILE_SKIP=true)"
        fi

        UPLOAD_SUCCESS_COUNT=$(( UPLOAD_SUCCESS_COUNT + svc_success ))
        _checkpoint_upload_links "$expected_total_uploads"
        if (( $(_permanent_link_count) <= permanent_before )); then
            log_error "  ${part_name}: no verified permanent Archive/MEGA copy (degraded)"
            degraded_parts+=("$part_name")
        fi
    done

    log_separator

    # Thumbnails are Discord-only by owner policy. The local thumbnail is
    # attached directly to the Discord webhook and is never uploaded here.

    # Live-chat replay → repo data/chat (the dashboard's source). Independent
    # of the archive.org upload above; either copy alone is still useful.
    publish_chat_to_repo || true

    log_separator

    # Export results (final checkpoint; links were already checkpointed
    # after every service above)
    local gofile_str pixeldrain_str archive_str mega_str st0807_str vikingfile_str
    gofile_str=$(_join_links "${GOFILE_LINKS[@]}")
    pixeldrain_str=$(_join_links "${PIXELDRAIN_LINKS[@]}")
    archive_str=$(_join_links "${ARCHIVE_LINKS[@]}")
    mega_str=$(_join_links "${MEGA_LINKS[@]}")
    st0807_str=$(_join_links "${ST0807_LINKS[@]}")
    vikingfile_str=$(_join_links "${VIKINGFILE_LINKS[@]}")
    _checkpoint_upload_links "$expected_total_uploads"

    local upload_elapsed=$(( $(now_epoch) - UPLOAD_START_TIME ))
    set_env "UPLOAD_ELAPSED_HUMAN" "$(format_duration_human "$upload_elapsed")"

    log_separator
    log_ok "═══ UPLOAD SUMMARY ═══"
    log_info "  Services succeeded : ${UPLOAD_SUCCESS_COUNT}/${expected_total_uploads} (${UPLOAD_TOTAL_SERVICES} active services)"
    log_info "  Total elapsed      : ${upload_elapsed}s"
    [[ -n "$gofile_str"       ]] && log_ok  "  Gofile       ✅ : ${GOFILE_LINKS[*]}"
    [[ -n "$pixeldrain_str"   ]] && log_ok  "  Pixeldrain   ✅ : ${PIXELDRAIN_LINKS[*]}"
    [[ -n "$archive_str"      ]] && log_ok  "  Archive.org  ✅ : ${ARCHIVE_LINKS[*]}"
    [[ -n "$mega_str"         ]] && log_ok  "  MEGA.nz      ✅ : ${MEGA_LINKS[*]}"
    [[ -n "$st0807_str"       ]] && log_ok  "  DropDrive    ✅ : ${ST0807_LINKS[*]}"
    [[ -n "$vikingfile_str"   ]] && log_ok  "  VikingFile   ✅ : ${VIKINGFILE_LINKS[*]}"
    log_separator

    if (( ${#degraded_parts[@]} > 0 )); then
        set_env "UPLOAD_DEGRADED_PARTS" "$(_join_links "${degraded_parts[@]}")"
        if [[ "${PERMANENT_UPLOAD_REQUIRED:-true}" == "false" ]]; then
            # Explicit test workflows only (temporary-host-only): never set
            # this on a real recording path.
            log_warn "Permanent-copy gate waived (PERMANENT_UPLOAD_REQUIRED=false); degraded parts: ${degraded_parts[*]}"
        else
            # Degraded failure: links above are checkpointed for stats/Discord,
            # and the workflow rescue artifact + alert + red gate fire on this
            # non-zero return. Temporary hosts alone are not success.
            if (( UPLOAD_SUCCESS_COUNT > 0 )); then
                set_env "UPLOAD_DEGRADED" "true"
            fi
            log_error "Degraded upload: part(s) without a verified permanent Archive/MEGA copy: ${degraded_parts[*]}"
            return 1
        fi
    else
        set_env "UPLOAD_PERMANENT_OK" "true"
    fi

    if (( UPLOAD_SUCCESS_COUNT == 0 )); then
        log_error "All cloud uploads failed"
        return 1
    fi

    return 0
}


# ═══════════════════════════════════════════════════════════════════════════════
#  RECORDING BACKUP (VOD-main nights only, 2026-12-27)
#  When the complete real VOD is MAIN on every service, the stream recording
#  is uploaded ONLY to MEGA as backup. If that MEGA upload fails or returns
#  no verified link, fall back to the other services so the backup copy is
#  never lost with the runner. Chat stays on the MAIN Archive item.
# ═══════════════════════════════════════════════════════════════════════════════
upload_recording_backup() {
    local backup_file="${RECORDING_BACKUP_FILE:-}"
    if [[ "${VOD_IS_MAIN:-false}" != "true" ]]; then
        log_info "Recording is MAIN (no complete VOD); no separate recording backup upload"
        set_env "RECORDING_BACKUP_UPLOAD" "not_needed"
        return 0
    fi
    if [[ "${RECORDING_BACKUP_IDENTICAL:-false}" == "true" || -z "$backup_file" ]]; then
        # Identical hash / already-VOD main: the main MEGA link is the backup.
        local main_mega=""
        main_mega=$(echo "${MEGA_LINKS:-}" | cut -d';' -f1 | cut -d'|' -f2)
        set_env "RECORDING_BACKUP_MEGA_LINK" "$main_mega"
        set_env "RECORDING_BACKUP_UPLOAD" "identical_to_main"
        log_info "Recording backup identical to main VOD; reusing main MEGA link, no second upload"
        return 0
    fi
    if [[ ! -s "$backup_file" ]]; then
        log_error "Recording backup file missing: $backup_file"
        set_env "RECORDING_BACKUP_UPLOAD" "missing_file"
        return 1
    fi
    log_header "RECORDING BACKUP → MEGA ONLY"
    log_info "Backup file: $(basename "$backup_file") ($(format_size "$(get_file_size "$backup_file")"))"

    MEGA_SECRET_EMAIL="${MEGA_SECRET_EMAIL:-${MEGA_EMAIL:-}}"
    MEGA_SECRET_PASSWORD="${MEGA_SECRET_PASSWORD:-${MEGA_PASSWORD:-}}"
    export MEGA_SECRET_EMAIL MEGA_SECRET_PASSWORD
    if [[ "${MEGA_SKIP:-false}" != "true" && -f "$SCRIPT_DIR/mega-rotate.sh" ]]; then
        source "$SCRIPT_DIR/mega-rotate.sh"
        select_mega_account || true
    fi

    MEGA_LINKS=()
    local mega_link=""
    if [[ "${MEGA_SKIP:-false}" != "true" ]] && upload_to_mega_with_failover "$backup_file" "RecordingBackup"; then
        if (( ${#MEGA_LINKS[@]} > 0 )); then
            mega_link=$(echo "${MEGA_LINKS[0]}" | cut -d'|' -f2)
        fi
    fi
    if [[ "$mega_link" == https://mega.nz/* ]]; then
        set_env "RECORDING_BACKUP_MEGA_LINK" "$mega_link"
        set_env "RECORDING_BACKUP_UPLOAD" "mega_only"
        log_ok "Recording backup on MEGA only: $mega_link"
        return 0
    fi

    # MEGA failed / no verified link: never lose the backup — other services.
    log_warn "Recording backup MEGA upload failed or link unverified; falling back to other services"
    export ARCHIVE_SKIP_CHAT="true"
    GOFILE_LINKS=(); PIXELDRAIN_LINKS=(); ARCHIVE_LINKS=(); ST0807_LINKS=(); VIKINGFILE_LINKS=()
    local fallback_links="" svc_ok=0
    if [[ "${GOFILE_SKIP:-false}" != "true" ]] && upload_to_gofile "$backup_file" "RecordingBackup"; then svc_ok=1; fi
    if [[ "${PIXELDRAIN_SKIP:-false}" != "true" ]] && upload_to_pixeldrain "$backup_file" "RecordingBackup"; then svc_ok=1; fi
    if [[ "${ARCHIVE_SKIP:-false}" != "true" ]] && upload_to_archive "$backup_file" "RecordingBackup"; then svc_ok=1; fi
    if [[ "${DROPDRIVE_SKIP:-false}" != "true" && "${ST0807_SKIP:-false}" != "true" ]] && upload_to_dropdrive "$backup_file" "RecordingBackup"; then svc_ok=1; fi
    if [[ "${VIKINGFILE_SKIP:-false}" != "true" ]] && upload_to_vikingfile "$backup_file" "RecordingBackup"; then svc_ok=1; fi
    local entry
    for entry in "${GOFILE_LINKS[@]}"; do fallback_links+="gofile|${entry#*|};"; done
    for entry in "${PIXELDRAIN_LINKS[@]}"; do fallback_links+="pixeldrain|${entry#*|};"; done
    for entry in "${ARCHIVE_LINKS[@]}"; do fallback_links+="archive|$(echo "$entry" | cut -d'|' -f2);"; done
    for entry in "${ST0807_LINKS[@]}"; do fallback_links+="dropdrive|${entry#*|};"; done
    for entry in "${VIKINGFILE_LINKS[@]}"; do fallback_links+="vikingfile|${entry#*|};"; done
    fallback_links="${fallback_links%;}"
    set_env "RECORDING_BACKUP_MEGA_LINK" ""
    set_env "RECORDING_BACKUP_FALLBACK_LINKS" "$fallback_links"
    if (( svc_ok == 1 )) && [[ -n "$fallback_links" ]]; then
        set_env "RECORDING_BACKUP_UPLOAD" "fallback_other_services"
        log_ok "Recording backup saved via fallback services: $fallback_links"
        return 0
    fi
    set_env "RECORDING_BACKUP_UPLOAD" "failed"
    log_error "Recording backup upload failed on MEGA and all fallback services"
    return 1
}

# ═══════════════════════════════════════════════════════════════════════════════
#  ENTRY POINT
# ═══════════════════════════════════════════════════════════════════════════════

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    if [[ "${1:-}" == "recording-backup" ]]; then
        upload_recording_backup
    else
        upload_to_clouds
    fi
fi
