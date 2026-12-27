#!/usr/bin/env bash
# VOD MEGA link capture: rclone link empty -> MEGAcmd export fallback.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

fail=0
check() { if [[ "$2" == "$3" ]]; then echo "ok: $1"; else echo "FAIL: $1 got [$2] want [$3]"; fail=1; fi; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
# Mock rclone: link returns empty (the 2026-12-27 failure), lsf lists file.
cat > "$tmp/bin/rclone" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *lsf*) echo "VOD_2026-12-27_ctSqsxM_yDo_Title.mp4" ;;
  *link*) echo "ERROR: link not supported" >&2; exit 1 ;;
esac
EOF
cat > "$tmp/bin/mega-login" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$tmp/bin/mega-logout" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$tmp/bin/mega-export" <<'EOF'
#!/usr/bin/env bash
echo "Exported https://mega.nz/file/TESTLINK#testkey"
EOF
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH"
export VOD_MEGA_ACCOUNTS_JSON='[{"email":"a@example.com","password":"pw1"},{"email":"b@example.com","password":"pw2"}]'
export VOD_RCLONE_CONF="$tmp/rclone.conf"
touch "$VOD_RCLONE_CONF"

# shellcheck disable=SC1091
source scripts/vod-mega-backup.sh

creds=$(_vod_pool_account_creds mega2)
check "bucket mega2 maps to second account" "${creds%%$'\t'*}" "b@example.com"

link=$(_vod_capture_mega_link mega1 "VOD_2026-12-27_ctSqsxM_yDo_Title.mp4" 2>/dev/null)
check "export fallback captures link" "$link" "https://mega.nz/file/TESTLINK#testkey"

exit "$fail"
