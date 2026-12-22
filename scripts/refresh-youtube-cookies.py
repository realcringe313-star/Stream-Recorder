#!/usr/bin/env python3
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  YOUTUBE COOKIE SELF-REFRESH (hands-free)                                    ║
# ║                                                                              ║
# ║  Runs inside GitHub Actions only. The YOUTUBE_COOKIES secret is loaded      ║
# ║  into a cookie jar, used for a normal logged-in YouTube visit so Google    ║
# ║  can rotate/extend the session cookies (Set-Cookie), and — only if the     ║
# ║  refreshed jar still validates — written back to the same GitHub secret    ║
# ║  as a libsodium sealed box. Cookie values never leave the runner except    ║
# ║  encrypted to GitHub, and are never printed.                                ║
# ║                                                                              ║
# ║  Safety: if the session looks logged out, a critical cookie disappears,    ║
# ║  or the earliest critical expiry moves backwards, nothing is uploaded     ║
# ║  and the existing secret is left untouched.                                 ║
# ║                                                                              ║
# ║  Env: YOUTUBE_COOKIES, GH_PAT (or GH_TOKEN) with Actions-secrets write,     ║
# ║       GITHUB_REPOSITORY, optional COOKIE_REFRESH_DRY_RUN=1                  ║
# ║  pip: requests pynacl                                                       ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

import base64
import hashlib
import http.cookiejar
import os
import sys
import tempfile
import time

CRITICAL = {
    "SID", "SSID", "HSID", "APISID", "SAPISID",
    "__Secure-1PSID", "__Secure-3PSID",
    "__Secure-1PAPISID", "__Secure-3PAPISID",
}
REFRESH_URLS = [
    "https://www.youtube.com/",
    "https://accounts.google.com/CheckCookie?continue=https://www.youtube.com/",
    "https://www.youtube.com/feed/subscriptions",
]
USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)
LOGGED_IN_MARKERS = ('"LOGGED_IN":true', '"loggedIn":true', '"ACCOUNT_MENU"',
                     '"signoutUrl"', '"accountName"')
LOGGED_OUT_MARKERS = ('"LOGIN_REQUIRED"', "accounts.google.com/ServiceLogin")


def decode_secret(raw):
    """Accept plain Netscape cookies.txt or base64 of it (repo convention)."""
    raw = (raw or "").strip()
    if not raw:
        return ""
    try:
        decoded = base64.b64decode(raw, validate=True).decode("utf-8", "strict")
        head = decoded.lstrip().splitlines()[0].lower() if decoded.strip() else ""
        if "netscape" in head or "mozilla" in head or ".youtube" in decoded:
            return decoded
    except Exception:
        pass
    return raw if raw.endswith("\n") else raw + "\n"


def load_jar(text):
    jar = http.cookiejar.MozillaCookieJar()
    with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as f:
        f.write(text)
        path = f.name
    os.chmod(path, 0o600)
    try:
        jar.load(path, ignore_discard=True, ignore_expires=True)
    finally:
        os.unlink(path)
    return jar


def jar_to_text(jar):
    with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as f:
        path = f.name
    os.chmod(path, 0o600)
    try:
        jar.save(path, ignore_discard=True, ignore_expires=True)
        with open(path) as f:
            return f.read()
    finally:
        os.unlink(path)


def critical_state(jar, now=None):
    """Return (present_names, earliest_expiry_or_None, expired_names)."""
    now = now or time.time()
    present, expiries, expired = set(), [], set()
    for cookie in jar:
        if cookie.name in CRITICAL:
            present.add(cookie.name)
            if cookie.expires:
                expiries.append(cookie.expires)
                if cookie.expires <= now:
                    expired.add(cookie.name)
    return present, (min(expiries) if expiries else None), expired


def fingerprint(text):
    lines = [ln for ln in text.splitlines()
             if ln.strip() and not ln.lstrip().startswith("#")]
    return hashlib.sha256("\n".join(sorted(lines)).encode()).hexdigest()


def validate(before_text, after_text, now=None):
    """Decide whether the refreshed jar is safe to upload. Returns (ok, reason)."""
    before = load_jar(before_text)
    after = load_jar(after_text)
    b_present, b_expiry, _ = critical_state(before, now)
    a_present, a_expiry, a_expired = critical_state(after, now)
    if not b_present:
        return False, "existing secret has no critical session cookies"
    missing = b_present - a_present
    if missing:
        return False, f"critical cookies lost during refresh: {sorted(missing)}"
    if a_expired:
        return False, f"critical cookies expired after refresh: {sorted(a_expired)}"
    if b_expiry and a_expiry and a_expiry < b_expiry - 3600:
        return False, "earliest critical expiry moved backwards"
    if len(list(after)) < max(3, len(list(before)) // 2):
        return False, "cookie count dropped drastically"
    return True, "ok"


def refresh_session(jar):
    """Visit YouTube logged-in so Google can rotate session cookies."""
    import requests

    session = requests.Session()
    session.cookies = jar
    session.headers.update({"User-Agent": USER_AGENT,
                            "Accept-Language": "en-US,en;q=0.9"})
    logged_in = False
    logged_out = False
    for url in REFRESH_URLS:
        try:
            resp = session.get(url, timeout=25)
        except Exception as exc:  # network hiccup: keep whatever rotated so far
            print(f"⚠️  refresh visit failed ({type(exc).__name__}), continuing")
            continue
        body = resp.text or ""
        if any(m in body for m in LOGGED_IN_MARKERS):
            logged_in = True
        if any(m in body for m in LOGGED_OUT_MARKERS):
            logged_out = True
        print(f"   visited {url.split('?')[0]} -> HTTP {resp.status_code}")
    return logged_in, logged_out


def set_secret(owner_repo, secret_name, secret_value, token):
    import requests
    from nacl import encoding, public

    headers = {"Authorization": f"Bearer {token}",
               "Accept": "application/vnd.github+json"}
    pk = requests.get(
        f"https://api.github.com/repos/{owner_repo}/actions/secrets/public-key",
        headers=headers, timeout=20)
    pk.raise_for_status()
    pk = pk.json()
    pub = public.PublicKey(pk["key"].encode(), encoding.Base64Encoder())
    sealed = public.SealedBox(pub).encrypt(secret_value.encode())
    resp = requests.put(
        f"https://api.github.com/repos/{owner_repo}/actions/secrets/{secret_name}",
        headers=headers,
        json={"encrypted_value": base64.b64encode(sealed).decode(),
              "key_id": pk["key_id"]},
        timeout=20)
    resp.raise_for_status()
    return resp.status_code


def main():
    raw = os.environ.get("YOUTUBE_COOKIES", "")
    token = (os.environ.get("GH_PAT") or os.environ.get("GH_TOKEN") or "").strip()
    repo = os.environ.get("GITHUB_REPOSITORY", "").strip()
    dry_run = os.environ.get("COOKIE_REFRESH_DRY_RUN", "") == "1"

    before_text = decode_secret(raw)
    if not before_text.strip():
        print("⚠️  YOUTUBE_COOKIES secret is empty — nothing to refresh. "
              "A fresh cookie must be seeded once by the owner.")
        return 0

    jar = load_jar(before_text)
    present, expiry, expired = critical_state(jar)
    days = int((expiry - time.time()) // 86400) if expiry else -1
    print(f"Loaded cookie jar: {len(list(jar))} cookies, "
          f"critical present={len(present)}, earliest critical expiry in {days}d")
    if not present or expired:
        print("❌ Existing cookie is already dead/expired; refusing to upload "
              "anything. Owner must seed a fresh cookie once.")
        return 1

    logged_in, logged_out = refresh_session(jar)
    if logged_out and not logged_in:
        print("❌ Session looks logged out; NOT uploading. Existing secret untouched.")
        return 1
    print(f"   logged-in markers seen: {logged_in}")

    after_text = jar_to_text(jar)
    ok, reason = validate(before_text, after_text)
    if not ok:
        print(f"❌ Refreshed jar failed validation ({reason}); NOT uploading.")
        return 1

    if fingerprint(before_text) == fingerprint(after_text):
        print("ℹ️  Google did not rotate any cookie this visit; session kept warm, "
              "secret unchanged.")
        return 0

    _, new_expiry, _ = critical_state(load_jar(after_text))
    new_days = int((new_expiry - time.time()) // 86400) if new_expiry else -1
    if dry_run:
        print(f"🧪 Dry run: refreshed jar validates (expiry in {new_days}d); "
              "would update YOUTUBE_COOKIES secret.")
        return 0
    if not token or not repo:
        print("❌ GH_PAT/GITHUB_REPOSITORY not set; cannot write the secret back. "
              "Give GH_PAT Actions-secrets write permission for this repo.")
        return 1
    try:
        code = set_secret(repo, "YOUTUBE_COOKIES", after_text, token)
    except Exception as exc:
        status = getattr(getattr(exc, "response", None), "status_code", "?")
        print(f"❌ Failed to update YOUTUBE_COOKIES secret (HTTP {status}). "
              "Check GH_PAT has Actions-secrets write permission for this repo.")
        return 1
    print(f"✅ YOUTUBE_COOKIES refreshed and written back (HTTP {code}); "
          f"earliest critical expiry now in {new_days}d. No values printed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
