#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  RECORDING LOCK, coordinates the main recorder + go-live sniper              ║
# ║                                                                              ║
# ║  Prevents both the main "Stream Recorder" and the "Go-Live Sniper" from      ║
# ║  capturing the SAME stream at the same time (wasteful duplicate).            ║
# ║                                                                              ║
# ║  DESIGN PRINCIPLE = FAIL-SAFE TOWARD CAPTURE:                                ║
# ║    Any error (API hiccup, corrupt lock, network) defaults to "proceed"       ║
# ║    (record). The ONLY thing that makes lock_acquire return "busy" is a       ║
# ║    clear, fresh lock held by the OTHER component for the same video.         ║
# ║    Skipping a recording = a lost stream (the VOD gets privated). A rare      ║
# ║    duplicate recording is infinitely preferable to a missed one.             ║
# ║                                                                              ║
# ║  Usage:                                                                      ║
# ║    source scripts/recording-lock.sh                                          ║
# ║    lock_acquire "<video_id>" "recorder"  && echo proceed                     ║
# ║    ... record ...                                                            ║
# ║    lock_release "<video_id>"                                                 ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

# (No set -e: this file is sourced. Every path must be fail-safe.)

LOCK_FILE="${RECORDING_LOCK_FILE:-data/recording_lock.json}"
LOCK_TTL="${RECORDING_LOCK_TTL:-21600}"   # 6h backstop; owner-run liveness below steals sooner

# C3 (audit 2026-12-26): is the lock owner's Actions run still alive?
# Returns 0 = alive (queued/in progress), 1 = dead (completed), 2 = unknown.
# A hard-killed job never runs its lock-release step; without this check its
# fresh lock blocked every later run for the whole TTL. Unknown stays
# conservative (defer) because a fresh same-video lock is usually real.
_lock_owner_run_alive() {
    local run_id="${1:-}"
    [[ "$run_id" =~ ^[0-9]+$ ]] || return 2
    [[ -n "${GH_PAT:-}" && -n "${GITHUB_REPOSITORY:-}" ]] || return 2
    local resp status
    resp=$(curl -s --max-time 15 \
        -H "Accept: application/vnd.github+json" \
        -H "Authorization: token ${GH_PAT}" \
        "https://api.github.com/repos/${GITHUB_REPOSITORY}/actions/runs/${run_id}" 2>/dev/null) || return 2
    status=$(printf '%s' "$resp" | jq -r '.status // empty' 2>/dev/null) || return 2
    case "$status" in
        queued|in_progress|waiting|requested|pending) return 0 ;;
        completed) return 1 ;;
        *) return 2 ;;
    esac
}

# Acquire the lock for $1 (video_id) as $2 (owner: recorder|sniper).
# Returns 0 = acquired (or error → proceed); 1 = busy (another component owns it).
lock_acquire() {
    local my_video="$1"
    local owner="${2:-recorder}"
    local my_run="${GITHUB_RUN_ID:-local-$$}"

    # No video id → nothing to lock → proceed (fail-safe).
    [[ -z "$my_video" ]] && return 0

    # No GH_PAT → can't coordinate → proceed (fail-safe; duplicate is OK).
    if [[ -z "${GH_PAT:-}" ]]; then
        return 0
    fi

    local lock=""
    lock=$(github_api_read_content "$LOCK_FILE" 2>/dev/null) || lock=""

    if [[ -n "$lock" && "$lock" != "{}" ]]; then
        local vid ow ts run
        vid=$(echo "$lock" | jq -r '.video_id // empty' 2>/dev/null)
        ow=$(echo "$lock" | jq -r '.owner // empty' 2>/dev/null)
        ts=$(echo "$lock" | jq -r '.started_at_epoch // 0' 2>/dev/null)
        run=$(echo "$lock" | jq -r '.run_id // empty' 2>/dev/null)
        [[ "$ts" =~ ^[0-9]+$ ]] || ts=0

        local now fresh
        now=$(date '+%s')
        fresh=0
        (( now - ts <= LOCK_TTL )) && fresh=1

        # A clear, fresh lock exists.
        if [[ -n "$vid" && "$vid" != "null" && "$fresh" == "1" ]]; then
            if [[ "$vid" != "$my_video" ]]; then
                # C3: only defer for the SAME video. A different live video
                # must record now; proceed without overwriting the other
                # capture's lock (release is ownership-checked, so this
                # run's cleanup cannot clear it either).
                log_warn "Lock held for different video '$vid' by '$ow'; recording '$my_video' anyway (fail-safe toward capture)"
                return 0
            fi
            # Only the same run may refresh its lease. A queued/new run of the
            # same component is still a different capture and must defer --
            # unless the owning run is provably dead (hard-killed before its
            # release step), in which case steal instead of blocking the
            # rest of the night behind a stale lock.
            if [[ "$ow" == "$owner" && "$run" == "$my_run" ]]; then
                : # proceed to (re)write below
            else
                local owner_alive_rc=0
                _lock_owner_run_alive "$run" || owner_alive_rc=$?
                if [[ "$owner_alive_rc" == "0" ]]; then
                    log_warn "Lock busy: '$vid' held by '$ow' run $run (age $(( (now - ts) / 60 )) min), deferring to avoid duplicate capture"
                    return 1
                elif [[ "$owner_alive_rc" == "1" ]]; then
                    log_warn "Lock owner run $run is completed but never released '$vid'; stealing stale lock"
                    : # proceed to (re)write below
                else
                    log_warn "Lock busy: '$vid' held by '$ow' (age $(( (now - ts) / 60 )) min, owner liveness unknown), deferring to avoid duplicate capture"
                    return 1
                fi
            fi
        fi
        # else: stale or empty lock → treat as free, proceed.
    fi

    # Write/refresh the lock. Failure to write must NOT block recording.
    local payload
    payload=$(jq -n \
        --arg v "$my_video" \
        --arg o "$owner" \
        --arg run "$my_run" \
        --argjson ts "$(date '+%s')" \
        --arg at "$(TZ='Asia/Karachi' date '+%Y-%m-%d %H:%M:%S PKT' 2>/dev/null)" \
        '{video_id:$v, owner:$o, run_id:$run, started_at_epoch:$ts, started_at:$at}' 2>/dev/null) || return 0
    github_api_write "$LOCK_FILE" "$payload" "Recording lock acquired: $my_video ($owner)" >/dev/null 2>&1 || return 0
    log_ok "Lock acquired: $my_video ($owner)"
    return 0
}

# Release (clear) the lock. Always best-effort.
lock_release() {
    local my_video="${1:-}"
    local owner="${2:-recorder}"
    local my_run="${GITHUB_RUN_ID:-local-$$}"
    if [[ -z "${GH_PAT:-}" || -z "$my_video" ]]; then return 0; fi
    local lock vid ow run
    lock=$(github_api_read_content "$LOCK_FILE" 2>/dev/null) || {
        log_warn "Lock ownership unreadable; leaving it for TTL expiry"
        return 0
    }
    vid=$(printf '%s' "$lock" | jq -r '.video_id // empty' 2>/dev/null) || return 0
    ow=$(printf '%s' "$lock" | jq -r '.owner // empty' 2>/dev/null) || return 0
    run=$(printf '%s' "$lock" | jq -r '.run_id // empty' 2>/dev/null) || return 0
    if [[ "$vid" != "$my_video" || "$ow" != "$owner" || "$run" != "$my_run" ]]; then
        log_info "Lock belongs to another capture; cleanup left it intact"
        return 0
    fi
    local payload
    payload=$(jq -n --argjson ts "$(date '+%s')" --arg run "$my_run" \
        '{video_id:null, owner:null, run_id:null, released_at_epoch:$ts, released_by_run:$run}' 2>/dev/null) || return 0
    # CAS failure means ownership may already have changed. Never retry a
    # stale clear against a new owner; its TTL is the safe fallback.
    github_api_write "$LOCK_FILE" "$payload" "Recording lock released: $my_video ($owner/$my_run)" >/dev/null 2>&1 || true
    log_info "Lock release attempted for owning run"
    return 0
}
