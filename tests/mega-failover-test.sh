#!/usr/bin/env bash
# Regression test: MEGA upload failover across accounts.csv + secret fallback.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"

FAILURES=0
ok()  { echo "  ✅ $1"; }
bad() { echo "  ❌ $1"; FAILURES=$((FAILURES + 1)); }

command -v jq >/dev/null 2>&1 || { echo "  ⏭  jq missing"; exit 0; }

FIX=$(mktemp -d)
trap 'rm -rf "$FIX"' EXIT
mkdir -p "$FIX/bin"

export MEGA_ATTEMPT_LOG="$FIX/attempts.log"

cat > "$FIX/bin/megamkdir" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$FIX/bin/megaput" <<'EOF'
#!/usr/bin/env bash
cfg=""
while (( $# > 0 )); do
  case "$1" in
    --config) cfg="$2"; shift 2 ;;
    *) shift ;;
  esac
done
email=$(awk -F'= ' '/^Username/{print $2}' "$cfg" | tr -d ' ')
echo "$email" >> "$MEGA_ATTEMPT_LOG"
count=$(wc -l < "$MEGA_ATTEMPT_LOG")
if [[ "$count" == "1" ]]; then
  echo "ERROR: Upload failed: Quota exceeded (EOVERQUOTA)" >&2
  exit 1
fi
exit 0
EOF

cat > "$FIX/bin/megals" <<'EOF'
#!/usr/bin/env bash
echo "https://mega.nz/file/TESTID123#KEY456 /Root/StreamRecorder/sample.mp4"
EOF

chmod +x "$FIX/bin/megamkdir" "$FIX/bin/megaput" "$FIX/bin/megals"
export PATH="$FIX/bin:$PATH"

echo "test video bytes" > "$FIX/sample.mp4"

# shellcheck disable=SC1091
source "$ROOT/scripts/utils.sh" >/dev/null 2>&1
# shellcheck disable=SC1091
source "$ROOT/scripts/upload-clouds.sh" >/dev/null 2>&1

export MEGA_ROTATE_INDEX=0
export MEGA_SECRET_EMAIL="secret-fallback@example.com"
export MEGA_SECRET_PASSWORD="secret-pass"
export MEGA_FAILOVER_RETRIES=1
export MEGACMD_SKIP=true

MEGA_LINKS=()
if upload_to_mega_with_failover "$FIX/sample.mp4" "HD" >/dev/null 2>&1; then
    ok "upload_to_mega_with_failover rotated past over-quota account and succeeded"
else
    bad "upload_to_mega_with_failover failed instead of rotating"
fi

ATTEMPTS=$(wc -l < "$MEGA_ATTEMPT_LOG" | tr -d ' ')
[[ "$ATTEMPTS" == "2" ]] && ok "failed fast on EOVERQUOTA (1 attempt on bad account, 1 on next)" || bad "expected 2 attempts across accounts, got $ATTEMPTS"
[[ "${MEGA_LINKS[0]:-}" == "HD|https://mega.nz/file/TESTID123#KEY456" ]] \
    && ok "exported rotated MEGA public link (${MEGA_LINKS[0]})" \
    || bad "unexpected MEGA_LINKS[0]: ${MEGA_LINKS[0]:-empty}"

echo "── 2: auto-provisions a fresh account when all existing accounts fail ──"
REAL_PY="$(command -v python3)"
mkdir -p "$FIX/pybin"
cat > "$FIX/pybin/python3" <<PYWRAP
#!/usr/bin/env bash
for arg in "\$@"; do
  if [[ "\$arg" == *"provision_account.py" ]]; then
    out=""
    prev=""
    for a in "\$@"; do
      [[ "\$prev" == "--out" ]] && out="\$a"
      prev="\$a"
    done
    printf '{"email":"auto-new@example.com","password":"AutoPass123!","provider":"mail.tm"}' > "\$out"
    chmod 600 "\$out"
    echo "Provisioned fresh MEGA account: auto-new@example.com"
    exit 0
  fi
done
exec "$REAL_PY" "\$@"
PYWRAP
chmod +x "$FIX/pybin/python3"

# Make megaput fail for all existing accounts, succeed only for auto-new@example.com
cat > "$FIX/bin/megaput" <<'EOF'
#!/usr/bin/env bash
cfg=""
while (( $# > 0 )); do
  case "$1" in
    --config) cfg="$2"; shift 2 ;;
    *) shift ;;
  esac
done
email=$(awk -F'= ' '/^Username/{print $2}' "$cfg" | tr -d ' ')
echo "$email" >> "$MEGA_ATTEMPT_LOG"
if [[ "$email" == "auto-new@example.com" ]]; then
  exit 0
fi
echo "ERROR: Upload failed: Quota exceeded (EOVERQUOTA)" >&2
exit 1
EOF
chmod +x "$FIX/bin/megaput"

: > "$MEGA_ATTEMPT_LOG"
MEGA_LINKS=()
if PATH="$FIX/pybin:$PATH" MEGA_AUTO_PROVISION=true \
    upload_to_mega_with_failover "$FIX/sample.mp4" "HD" >/dev/null 2>&1; then
    ok "upload_to_mega_with_failover auto-provisioned and uploaded"
else
    bad "upload_to_mega_with_failover failed to use auto-provisioned account"
fi
grep -Fxq "auto-new@example.com" "$MEGA_ATTEMPT_LOG" \
    && ok "upload attempted using newly provisioned email" \
    || bad "newly provisioned email was never attempted"

echo
if (( FAILURES > 0 )); then
    echo "RESULT: ❌ ${FAILURES} failure(s)"
    exit 1
fi
echo "RESULT: ✅ MEGA failover works across accounts"
