#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  RCLONE MEGA POOL MANAGER                                                    ║
# ║  Pools multiple free MEGA accounts (mega1, mega2, mega3...) into one         ║
# ║  unified rclone union remote (`mega_pool:`) and uploads fill-in-order so     ║
# ║  Folder 1 fills to capacity before automatically spilling to Folder 2, etc.  ║
# ╚══════════════════════════════════════════════════════════════════════════════╝
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RCLONE_CONF="${RCLONE_CONF:-/tmp/rclone_mega_pool.conf}"
RCLONE_UNION="${RCLONE_UNION:-mega_pool}"
RCLONE_MEGA_FOLDER="${RCLONE_MEGA_FOLDER:-The_Muslim_Lantern_Collection}"
# Safety reserve in MiB so we never slam into a 20 GB hard cap mid-upload.
RCLONE_MEGA_MIN_FREE_MB="${RCLONE_MEGA_MIN_FREE_MB:-512}"
# When every existing MEGA account is full/failing, auto-create a fresh one.
MEGA_AUTO_PROVISION="${MEGA_AUTO_PROVISION:-true}"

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

_rc_append_account() {
    local email="$1" pass="$2"
    local folder="${RCLONE_MEGA_FOLDER#/}"
    local last_num next_num obs new_remote new_upstream
    last_num=$(_rc_remotes | sed 's/^mega//' | sort -n | tail -1 || echo 0)
    [[ "$last_num" =~ ^[0-9]+$ ]] || last_num=0
    next_num=$(( last_num + 1 ))
    new_remote="mega${next_num}"
    obs=$(rclone obscure "$pass" 2>/dev/null) || return 1
    [[ -n "$obs" ]] || return 1
    new_upstream="${new_remote}:${folder}"
    [[ -z "$folder" ]] && new_upstream="${new_remote}:"

    python3 - "$RCLONE_CONF" "$RCLONE_UNION" "$new_remote" "$email" "$obs" "$new_upstream" <<'PY'
import os, sys
from pathlib import Path

conf_path, union_name, remote, email, obs, upstream = sys.argv[1:7]
p = Path(conf_path)
text = p.read_text(encoding="utf-8") if p.is_file() else ""
lines = text.splitlines()
out = []
in_union = False
updated_union = False
for line in lines:
    stripped = line.strip()
    if stripped.startswith("[") and stripped.endswith("]"):
        in_union = (stripped[1:-1] == union_name)
    if in_union and stripped.startswith("upstreams"):
        key, _, val = line.partition("=")
        vals = val.strip().split()
        if upstream not in vals:
            vals.append(upstream)
        out.append(f"{key.strip()} = {' '.join(vals)}")
        updated_union = True
        continue
    out.append(line)

block = [
    "",
    f"[{remote}]",
    "type = mega",
    f"user = {email}",
    f"pass = {obs}",
    "",
]
out.extend(block)
if not updated_union:
    out.extend([
        f"[{union_name}]",
        "type = union",
        f"upstreams = {upstream}",
        "action_policy = epall",
        "create_policy = ff",
        "search_policy = ff",
        "",
    ])
p.write_text("\n".join(out).lstrip("\n") + "\n", encoding="utf-8")
os.chmod(p, 0o600)
PY
    echo "$new_remote"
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

    # Auto-provision a fresh 20 GB account when every existing account is full/failing.
    if [[ "${MEGA_AUTO_PROVISION:-true}" == "true" ]] && [[ -f "$SCRIPT_DIR/mega/provision_account.py" ]]; then
        echo "INFO: all existing MEGA accounts full/failed — auto-provisioning a fresh account" >&2
        local prov_json prov_email prov_pass new_remote
        prov_json=$(mktemp /tmp/mega_pool_prov_XXXX.json)
        if python3 "$SCRIPT_DIR/mega/provision_account.py" --out "$prov_json" >&2 && [[ -s "$prov_json" ]]; then
            prov_email=$(jq -r '.email // empty' "$prov_json" 2>/dev/null || true)
            prov_pass=$(jq -r '.password // empty' "$prov_json" 2>/dev/null || true)
            rm -f "$prov_json"
            if [[ -n "$prov_email" && -n "$prov_pass" ]]; then
                if new_remote=$(_rc_append_account "$prov_email" "$prov_pass") && [[ -n "$new_remote" ]]; then
                    rclone --config "$RCLONE_CONF" mkdir "${new_remote}:${folder}" >/dev/null 2>&1 || true
                    if rclone --config "$RCLONE_CONF" copyto --retries 3 --low-level-retries 5 \
                        "$local_file" "${new_remote}:${folder}/${remote_name}" >&2; then
                        echo "UPLOADED|${new_remote}|${remote_name}"
                        return 0
                    fi
                fi
            fi
        else
            rm -f "$prov_json"
        fi
    fi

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
