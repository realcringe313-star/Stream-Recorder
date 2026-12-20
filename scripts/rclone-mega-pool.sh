#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  RCLONE MEGA POOL MANAGER                                                    ║
# ║  Pools multiple free MEGA accounts (mega1, mega2, mega3...) into one         ║
# ║  unified rclone union remote (`mega_pool:`) and uploads fill-in-order so     ║
# ║  Folder 1 fills to capacity before automatically spilling to Folder 2, etc.  ║
# ╚══════════════════════════════════════════════════════════════════════════════╝
set -uo pipefail

RCLONE_CONF="${RCLONE_CONF:-/tmp/rclone_mega_pool.conf}"
RCLONE_UNION="${RCLONE_UNION:-mega_pool}"
RCLONE_MEGA_FOLDER="${RCLONE_MEGA_FOLDER:-The_Muslim_Lantern_Collection}"
# Safety reserve in MiB so we never slam into a 20 GB hard cap mid-upload.
RCLONE_MEGA_MIN_FREE_MB="${RCLONE_MEGA_MIN_FREE_MB:-512}"

_rc_remotes() {
    rclone --config "$RCLONE_CONF" listremotes 2>/dev/null \
        | sed 's/:$//' \
        | grep -E '^mega[0-9]+$' \
        | sort -V
}

_rc_remote_free_bytes() {
    local remote="$1"
    local json free
    json=$(rclone --config "$RCLONE_CONF" about "${remote}:" --json 2>/dev/null) || { echo "-1"; return 1; }
    free=$(printf '%s' "$json" | jq -r '.free // -1' 2>/dev/null || echo "-1")
    [[ "$free" =~ ^[0-9]+$ ]] || { echo "-1"; return 1; }
    echo "$free"
    return 0
}

_rc_remote_total_used() {
    local remote="$1"
    rclone --config "$RCLONE_CONF" about "${remote}:" --json 2>/dev/null \
        | jq -r '[((.used // 0) / 1073741824 * 100 | round / 100), ((.total // 0) / 1073741824 * 100 | round / 100), ((.free // 0) / 1073741824 * 100 | round / 100)] | @tsv' 2>/dev/null
}

pool_status() {
    local r stats used total free
    local grand_used=0 grand_free=0 grand_total=0 ok_count=0
    while IFS= read -r r; do
        [[ -z "$r" ]] && continue
        if stats=$(_rc_remote_total_used "$r") && [[ -n "$stats" ]]; then
            read -r used total free <<< "$stats"
            printf "  %-8s used=%6s GB / total=%6s GB (free=%6s GB)\n" "$r" "$used" "$total" "$free"
            grand_used=$(awk -v a="$grand_used" -v b="$used" 'BEGIN{printf "%.2f", a+b}')
            grand_total=$(awk -v a="$grand_total" -v b="$total" 'BEGIN{printf "%.2f", a+b}')
            grand_free=$(awk -v a="$grand_free" -v b="$free" 'BEGIN{printf "%.2f", a+b}')
            ok_count=$(( ok_count + 1 ))
        else
            printf "  %-8s UNREACHABLE / LOGIN FAILED\n" "$r"
        fi
    done < <(_rc_remotes)
    printf "  TOTAL    %d active account(s): %s GB used / %s GB total (%s GB free)\n" \
        "$ok_count" "$grand_used" "$grand_total" "$grand_free"
}

pool_list() {
    rclone --config "$RCLONE_CONF" lsf "${RCLONE_UNION}:" --files-only 2>/dev/null
}

pool_pick_remote() {
    local need_bytes="${1:-0}"
    [[ "$need_bytes" =~ ^[0-9]+$ ]] || need_bytes=0
    local reserve_bytes=$(( RCLONE_MEGA_MIN_FREE_MB * 1024 * 1024 ))
    local required=$(( need_bytes + reserve_bytes ))
    local r free

    while IFS= read -r r; do
        [[ -z "$r" ]] && continue
        free=$(_rc_remote_free_bytes "$r") || continue
        if (( free >= required )); then
            echo "$r"
            return 0
        fi
    done < <(_rc_remotes)

    return 1
}

pool_folder_link() {
    local remote="$1"
    local folder="${RCLONE_MEGA_FOLDER#/}"
    local target="${remote}:${folder}"
    rclone --config "$RCLONE_CONF" link "$target" 2>/dev/null | grep -oE 'https://mega\.nz/[^[:space:]]+' | head -1 || true
}

pool_upload() {
    local local_file="$1"
    local remote_name="${2:-$(basename "$local_file")}"
    [[ -s "$local_file" ]] || { echo "ERROR: local file missing/empty: $local_file" >&2; return 1; }

    # Deduplicate across the ENTIRE unified pool so we never upload twice.
    if rclone --config "$RCLONE_CONF" lsf "${RCLONE_UNION}:" --files-only 2>/dev/null | grep -Fxq "$remote_name"; then
        echo "EXISTS|${RCLONE_UNION}|${remote_name}"
        return 0
    fi

    local file_bytes
    file_bytes=$(stat -c %s "$local_file" 2>/dev/null || stat -f %z "$local_file" 2>/dev/null || echo 0)
    local folder="${RCLONE_MEGA_FOLDER#/}"
    local reserve_bytes=$(( RCLONE_MEGA_MIN_FREE_MB * 1024 * 1024 ))
    local required=$(( file_bytes + reserve_bytes ))

    local r free
    while IFS= read -r r; do
        [[ -z "$r" ]] && continue
        free=$(_rc_remote_free_bytes "$r") || {
            echo "WARN: skipping unreachable remote $r" >&2
            continue
        }
        if (( free < required )); then
            echo "INFO: $r full for this file (free=$(( free / 1048576 ))MB < need=$(( required / 1048576 ))MB), trying next" >&2
            continue
        fi
        rclone --config "$RCLONE_CONF" mkdir "${r}:${folder}" >/dev/null 2>&1 || true
        if rclone --config "$RCLONE_CONF" copyto --retries 3 --low-level-retries 5 \
            "$local_file" "${r}:${folder}/${remote_name}" >&2; then
            echo "UPLOADED|${r}|${remote_name}"
            return 0
        fi
        echo "WARN: upload failed on $r, spilling over to next account" >&2
    done < <(_rc_remotes)

    echo "ERROR: no MEGA account in pool had space/succeeded for $remote_name" >&2
    return 1
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    cmd="${1:-status}"
    shift || true
    case "$cmd" in
        status) pool_status ;;
        list)   pool_list ;;
        pick)   pool_pick_remote "${1:-0}" ;;
        link)   pool_folder_link "${1:?remote name required (e.g. mega1)}" ;;
        upload) pool_upload "${1:?local file required}" "${2:-}" ;;
        *)
            echo "Usage: $0 {status|list|pick <bytes>|link <remote>|upload <file> [remote_name]}" >&2
            exit 2
            ;;
    esac
fi
