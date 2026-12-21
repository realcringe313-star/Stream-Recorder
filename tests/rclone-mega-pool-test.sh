#!/usr/bin/env bash
# Regression test for the rclone multi-account MEGA pool:
#   1. generate_rclone_conf.py creates mega1..megaN + union remote [mega_pool]
#      with obscured passwords (no plaintext leaked) and chmod 600.
#   2. rclone-mega-pool.sh deduplicates files already in mega_pool:.
#   3. When mega1 is below (file_size + safety reserve), upload spills to mega2.
#   4. pool_folder_link extracts mega.nz share link cleanly.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"

FAILURES=0
ok()  { echo "  ✅ $1"; }
bad() { echo "  ❌ $1"; FAILURES=$((FAILURES + 1)); }

command -v jq >/dev/null 2>&1 || { echo "  ⏭  jq missing, skipping"; exit 0; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/state"
export PATH="$WORK/bin:$PATH"
export MOCK_STATE="$WORK/state"
: > "$MOCK_STATE/uploads.log"

cat > "$WORK/bin/rclone" <<'EOF'
#!/usr/bin/env bash
set -u
# Strip --config <path>
args=()
while (( $# > 0 )); do
    case "$1" in
        --config) shift 2 ;;
        *) args+=("$1"); shift ;;
    esac
done
cmd="${args[0]:-}"
case "$cmd" in
    obscure)
        # Emit an opaque obscured string that does not contain the plaintext.
        printf 'OBS_%s\n' "$(printf '%s' "${args[1]:-}" | base64 | tr -d '\n')"
        exit 0
        ;;
    listremotes)
        printf 'mega1:\nmega2:\nmega_pool:\n'
        exit 0
        ;;
    about)
        remote="${args[1]:-}"
        case "$remote" in
            mega1:) echo '{"total":21474836480,"used":21400000000,"free":74836480}' ;;
            mega2:) echo '{"total":21474836480,"used":1073741824,"free":20401094656}' ;;
            *) exit 1 ;;
        esac
        exit 0
        ;;
    lsf)
        echo "existing_video.mp4"
        exit 0
        ;;
    mkdir)
        exit 0
        ;;
    copyto)
        dest="${args[$(( ${#args[@]} - 1 ))]}"
        echo "$dest" >> "$MOCK_STATE/uploads.log"
        exit 0
        ;;
    link)
        echo "https://mega.nz/folder/POOLTEST123#KEYABC"
        exit 0
        ;;
    *)
        exit 1
        ;;
esac
EOF
chmod +x "$WORK/bin/rclone"

echo "── 1: generate_rclone_conf.py creates obscured union config ──"
CONF="$WORK/rclone.conf"
if MEGA_ACCOUNTS_JSON='[{"email":"one@example.com","password":"SecretPasswordOne"},{"email":"two@example.com","password":"SecretPasswordTwo"},{"email":"ONE@example.com","password":"DuplicateShouldSkip"}]' \
    python3 "$ROOT/scripts/mega/generate_rclone_conf.py" --out "$CONF" --folder "My_Collection" --union-name "mega_pool" >/dev/null 2>&1; then
    ok "generate_rclone_conf.py succeeded"
else
    bad "generate_rclone_conf.py failed"
fi
grep -q '^\[mega1\]' "$CONF" && grep -q '^\[mega2\]' "$CONF" && ok "created mega1 and mega2 remotes" || bad "missing mega1/mega2 remotes"
! grep -q '^\[mega3\]' "$CONF" && ok "deduplicated duplicate email case-insensitively" || bad "duplicate email was not deduplicated"
grep -q '^type = union' "$CONF" && grep -q 'upstreams = mega1:My_Collection mega2:My_Collection' "$CONF" \
    && ok "created [mega_pool] union remote pointing at both folders" \
    || bad "union remote misconfigured"
OBS_ONE="OBS_$(printf '%s' 'SecretPasswordOne' | base64 | tr -d '\n')"
! grep -q 'SecretPasswordOne' "$CONF" && grep -q "$OBS_ONE" "$CONF" \
    && ok "password obscured (no plaintext written)" \
    || bad "plaintext password leaked into rclone.conf"

echo "── 2: rclone-mega-pool.sh deduplicates and spills full mega1 -> mega2 ──"
export RCLONE_CONF="$CONF"
export RCLONE_UNION="mega_pool"
export RCLONE_MEGA_FOLDER="My_Collection"
export RCLONE_MEGA_MIN_FREE_MB=512

printf 'video-bytes-here' > "$WORK/new_video.mp4"

OUT_EXIST=$(bash "$ROOT/scripts/rclone-mega-pool.sh" upload "$WORK/new_video.mp4" "existing_video.mp4")
[[ "$OUT_EXIST" == "EXISTS|mega_pool|existing_video.mp4" ]] \
    && ok "skipped file already present in mega_pool:" \
    || bad "expected EXISTS, got '$OUT_EXIST'"

OUT_UP=$(bash "$ROOT/scripts/rclone-mega-pool.sh" upload "$WORK/new_video.mp4" "new_video.mp4")
[[ "$OUT_UP" == "UPLOADED|mega2|new_video.mp4" ]] \
    && ok "spilled automatically from full mega1 to mega2" \
    || bad "expected UPLOADED|mega2|new_video.mp4, got '$OUT_UP'"

grep -Fxq 'mega2:My_Collection/new_video.mp4' "$MOCK_STATE/uploads.log" \
    && ok "rclone copyto targeted mega2:My_Collection/new_video.mp4" \
    || bad "unexpected upload destination: $(cat "$MOCK_STATE/uploads.log")"

LINK=$(bash "$ROOT/scripts/rclone-mega-pool.sh" link mega2)
[[ "$LINK" == "https://mega.nz/folder/POOLTEST123#KEYABC" ]] \
    && ok "exported folder link cleanly" \
    || bad "unexpected folder link: '$LINK'"

echo "── 3: auto-provisions mega3 when mega1 and mega2 are both full ──"
REAL_PY="$(command -v python3)"
mkdir -p "$WORK/pybin"
cat > "$WORK/pybin/python3" <<PYWRAP
#!/usr/bin/env bash
for arg in "\$@"; do
  if [[ "\$arg" == *"provision_account.py" ]]; then
    out=""
    prev=""
    for a in "\$@"; do
      [[ "\$prev" == "--out" ]] && out="\$a"
      prev="\$a"
    done
    printf '{"email":"auto3@example.com","password":"AutoPoolPass!","provider":"mail.tm"}' > "\$out"
    chmod 600 "\$out"
    echo "Provisioned fresh MEGA account: auto3@example.com"
    exit 0
  fi
done
exec "$REAL_PY" "\$@"
PYWRAP
chmod +x "$WORK/pybin/python3"

cat > "$WORK/bin/rclone" <<'EOF'
#!/usr/bin/env bash
set -u
args=()
while (( $# > 0 )); do
    case "$1" in
        --config) shift 2 ;;
        *) args+=("$1"); shift ;;
    esac
done
cmd="${args[0]:-}"
case "$cmd" in
    obscure)
        printf 'OBS_%s\n' "$(printf '%s' "${args[1]:-}" | base64 | tr -d '\n')"
        exit 0
        ;;
    listremotes)
        printf 'mega1:\nmega2:\nmega_pool:\n'
        exit 0
        ;;
    about)
        # Both existing accounts are full
        echo '{"total":21474836480,"used":21450000000,"free":24836480}'
        exit 0
        ;;
    lsf)
        exit 0
        ;;
    mkdir)
        exit 0
        ;;
    copyto)
        dest="${args[$(( ${#args[@]} - 1 ))]}"
        echo "$dest" >> "$MOCK_STATE/uploads.log"
        exit 0
        ;;
    *)
        exit 1
        ;;
esac
EOF
chmod +x "$WORK/bin/rclone"
: > "$MOCK_STATE/uploads.log"

OUT_AUTO=$(PATH="$WORK/pybin:$PATH" MEGA_AUTO_PROVISION=true \
    bash "$ROOT/scripts/rclone-mega-pool.sh" upload "$WORK/new_video.mp4" "spillover_auto.mp4")
[[ "$OUT_AUTO" == "UPLOADED|mega3|spillover_auto.mp4" ]] \
    && ok "auto-provisioned mega3 and uploaded when pool was full" \
    || bad "expected UPLOADED|mega3|spillover_auto.mp4, got '$OUT_AUTO'"
grep -q '^\[mega3\]' "$CONF" && grep -q 'mega3:My_Collection' "$CONF" \
    && ok "appended mega3 to rclone.conf and union upstreams" \
    || bad "mega3 not properly added to rclone.conf"
! grep -q 'AutoPoolPass!' "$CONF" \
    && ok "auto-provisioned password obscured in rclone.conf" \
    || bad "plaintext auto-provisioned password leaked into rclone.conf"

echo
if (( FAILURES > 0 )); then
    echo "RESULT: ❌ ${FAILURES} failure(s)"
    exit 1
fi
echo "RESULT: ✅ rclone MEGA pool tests pass"
