#!/usr/bin/env bash
# Install official MEGAcmd (mega-login/mega-put/mega-export) plus megatools
# fallback on Ubuntu runners so MEGA uploads work natively with X-Hashcash.
set -uo pipefail

INSTALL_DIR="/opt/megatools"
FALLBACK_VER="megatools-1.12.3.20261204"
BASE_URL="https://xff.cz/megatools/builds"
MEGACMD_URL="https://mega.nz/linux/repo/xUbuntu_24.04/amd64/megacmd-xUbuntu_24.04_amd64.deb"

if ! command -v mega-put >/dev/null 2>&1; then
    deb_tmp=$(mktemp -d)
    if curl -fsSL --max-time 90 "$MEGACMD_URL" -o "${deb_tmp}/megacmd.deb" 2>/dev/null; then
        sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
        if sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${deb_tmp}/megacmd.deb" >/dev/null 2>&1; then
            echo "✅ Installed official MEGAcmd ($(mega-version 2>/dev/null | head -1 || echo 'ready'))"
        fi
    fi
    rm -rf "$deb_tmp"
fi

_is_modern_megatools() {
    local bin="" ver major minor
    if [[ -x "${INSTALL_DIR}/megatools" ]]; then
        bin="${INSTALL_DIR}/megatools"
    elif command -v megatools >/dev/null 2>&1; then
        bin="$(command -v megatools)"
    else
        return 1
    fi
    ver=$("$bin" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1 || true)
    [[ -n "$ver" ]] || return 1
    major="${ver%%.*}"
    minor="${ver#*.}"; minor="${minor%%.*}"
    if (( major > 1 )) || (( major == 1 && minor >= 12 )); then
        return 0
    fi
    return 1
}

if _is_modern_megatools && command -v megaput >/dev/null 2>&1; then
    exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

latest=$(curl -fsSL --max-time 15 "${BASE_URL}/LATEST" 2>/dev/null | tr -d '[:space:]' || true)
[[ "$latest" =~ ^megatools-[0-9]+\.[0-9]+ ]] || latest="$FALLBACK_VER"
tar_url="${BASE_URL}/builds/${latest}-linux-x86_64.tar.gz"

install_ok=false
if curl -fsSL --max-time 60 "$tar_url" -o "$tmp/megatools.tar.gz" 2>/dev/null || \
   curl -fsSL --max-time 60 "${BASE_URL}/builds/${FALLBACK_VER}-linux-x86_64.tar.gz" -o "$tmp/megatools.tar.gz" 2>/dev/null; then
    tar -xzf "$tmp/megatools.tar.gz" -C "$tmp" 2>/dev/null || true
    extracted=$(find "$tmp" -maxdepth 2 -type f -name 'megatools' | head -1 || true)
    if [[ -n "$extracted" && -s "$extracted" ]]; then
        srcdir="$(dirname "$extracted")"
        sudo mkdir -p "$INSTALL_DIR"
        sudo cp -f "$extracted" "${INSTALL_DIR}/megatools"
        sudo chmod a+rx "${INSTALL_DIR}/megatools"
        if [[ -f "${srcdir}/ca-certificates.crt" ]]; then
            sudo cp -f "${srcdir}/ca-certificates.crt" "${INSTALL_DIR}/ca-certificates.crt"
            sudo chmod a+r "${INSTALL_DIR}/ca-certificates.crt"
        fi
        sudo ln -sf "${INSTALL_DIR}/megatools" /usr/local/bin/megatools
        for sub in put ls mkdir df dl get rm copy export reg test passwd; do
            printf '#!/usr/bin/env bash\nexec %s/megatools %s "$@"\n' "$INSTALL_DIR" "$sub" \
                | sudo tee "/usr/local/bin/mega${sub}" >/dev/null
            sudo chmod a+rx "/usr/local/bin/mega${sub}"
        done
        install_ok=true
        echo "✅ Installed upstream megatools ($("$INSTALL_DIR/megatools" --version 2>/dev/null | head -1))"
    fi
fi

if [[ "$install_ok" != true ]]; then
    echo "⚠️ Upstream megatools download failed; falling back to apt megatools" >&2
    sudo apt-get update -qq >/dev/null 2>&1 || true
    sudo apt-get install -y -qq megatools >/dev/null 2>&1 || true
fi
