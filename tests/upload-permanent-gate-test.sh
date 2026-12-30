#!/usr/bin/env bash
# C6 regression: upload success must be per part with a verified permanent
# Archive/MEGA copy, not an aggregate counter across services/parts.
# Temporary-host-only success is degraded failure, links checkpointed to
# GITHUB_ENV immediately (before the next service runs).
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fail=0
check() { if [[ "$2" == "$3" ]]; then echo "GREEN $1"; else echo "RED $1: got [$2] want [$3]"; fail=1; fi; }

run_case() {
    # $1 archive mode: ok|fail|first-ok  $2 files list  $3 permanent required
    (
        export GITHUB_ENV="$TMP/env.$RANDOM"; : > "$GITHUB_ENV"
        echo "$GITHUB_ENV" > "$TMP/last_env"
        export PROCESSED_FILES_LIST="$2"
        export GOFILE_SKIP=false PIXELDRAIN_SKIP=true MEGA_SKIP=true
        export ARCHIVE_SKIP=false ARCHIVE_ACCESS_KEY=dummy
        export DROPDRIVE_SKIP=true ST0807_SKIP=true VIKINGFILE_SKIP=true
        export PERMANENT_UPLOAD_REQUIRED="$3"
        unset MEGA_EMAIL MEGA_SECRET_EMAIL
        source "$ROOT/scripts/upload-clouds.sh"
        # Mocks replace network services; no credentials/accounts are read.
        upload_to_gofile() { GOFILE_LINKS+=("$2|gofile-link-$2"); return 0; }
        publish_chat_to_repo() { return 0; }
        ARCHIVE_CALLS=0
        # upload_to_archive receives file as $1; mode is captured via env:
        upload_to_archive() {
            grep -q '^GOFILE_LINKS=.*gofile-link' "$GITHUB_ENV" \
                && echo checkpointed >> "$TMP/checkpoint_proof"
            ARCHIVE_CALLS=$((ARCHIVE_CALLS+1))
            case "$ARCHIVE_MODE" in
                ok) ARCHIVE_LINKS+=("$2|https://archive.org/details/item-$ARCHIVE_CALLS|item-$ARCHIVE_CALLS"); return 0;;
                first-ok)
                    if (( ARCHIVE_CALLS == 1 )); then
                        ARCHIVE_LINKS+=("$2|https://archive.org/details/item-1|item-1"); return 0
                    fi
                    return 1;;
                *) return 1;;
            esac
        }
        export ARCHIVE_MODE="$1"
        sleep() { :; }
        upload_to_clouds >/dev/null 2>&1
    )
    echo $?
}

printf x > "$TMP/a.mp4"; printf x > "$TMP/b.mp4"; printf x > "$TMP/c.mp4"

# 1. Temporary host only -> degraded failure, flag + links checkpointed.
rc=$(run_case fail "$TMP/a.mp4" true)
check "gofile-only is degraded failure" "$rc" "1"
check "UPLOAD_DEGRADED set" "$(grep -c '^UPLOAD_DEGRADED=true' "$(cat "$TMP/last_env")")" "1"
check "gofile link checkpointed" "$([[ $(grep -c '^GOFILE_LINKS=.*gofile-link' "$(cat "$TMP/last_env")") -ge 1 ]] && echo yes)" "yes"

# 2. Permanent copy present -> success.
rc=$(run_case ok "$TMP/a.mp4" true)
check "archive copy succeeds" "$rc" "0"
check "UPLOAD_PERMANENT_OK set" "$(grep -c '^UPLOAD_PERMANENT_OK=true' "$(cat "$TMP/last_env")")" "1"

# 3. Aggregate trap: part 1 permanent, part 2 temporary-only (both named
#    HD when <=2 files) -> still degraded failure.
rc=$(run_case first-ok "$TMP/a.mp4|$TMP/b.mp4" true)
check "one part without permanent copy fails" "$rc" "1"

# 4. Missing part file -> degraded failure even if other part is permanent.
rc=$(run_case ok "$TMP/a.mp4|$TMP/missing.mp4" true)
check "missing part fails" "$rc" "1"

# 5. Explicit temporary-host-only test waiver -> success.
rc=$(run_case fail "$TMP/a.mp4" false)
check "explicit waiver succeeds" "$rc" "0"

# 6. Checkpoint happened before Archive ran, not only at the end.
check "links checkpointed immediately" "$([[ -s "$TMP/checkpoint_proof" ]] && echo yes)" "yes"

# 7. Workflow wiring: degraded still publishes links/stats, rescue+alert+red
#    gate key off upload failure, auto-retry excludes degraded.
WF="$ROOT/.github/workflows/stream-recorder.yml"
grep -q "env.UPLOAD_DEGRADED == 'true'" "$WF" \
    && grep -q "env.UPLOAD_DEGRADED != 'true'" "$WF" \
    && grep -q "steps.upload.outcome == 'failure'" "$WF" \
    && echo "GREEN workflow degraded wiring" || { echo "RED workflow degraded wiring"; fail=1; }
grep -q "steps.upload.outcome != 'success'" "$ROOT/.github/workflows/stream-sniper.yml" \
    && echo "GREEN sniper degraded alert wiring" || { echo "RED sniper wiring"; fail=1; }
# Waiver must never appear on real recording paths.
if grep -q 'PERMANENT_UPLOAD_REQUIRED=false' "$WF" "$ROOT/.github/workflows/stream-sniper.yml"; then
    echo "RED waiver on real recording path"; fail=1
else
    echo "GREEN no waiver on real recording paths"
fi

exit "$fail"
