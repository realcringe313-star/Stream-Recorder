#!/usr/bin/env python3
"""Refresh YouTube cookies from GitHub Actions and update YOUTUBE_COOKIES.

Modes
-----
rotate : load the current cookies from the YOUTUBE_COOKIES secret into Chrome,
         open YouTube, let Google rotate the session cookies, export them and
         write them back to the secret. No Google password is used.
login  : sign in to Google/YouTube with YT_EMAIL + YT_PASSWORD (+ YT_TOTP_SECRET
         when 2FA is enabled), export the cookies and write them to the secret.
auto   : try rotate first; if that fails, fall back to login.

Environment / secrets
---------------------
YOUTUBE_COOKIES        current cookies (Netscape text or base64)
YT_EMAIL               Google account email (use a burner account)
YT_PASSWORD            Google account password
YT_TOTP_SECRET         base32 authenticator-app secret (for 2FA)
GH_PAT                 token allowed to update repository Actions secrets
GITHUB_REPOSITORY      owner/repo (set automatically by GitHub Actions)
YT_COOKIE_SECRET_NAME  secret name to update (default: YOUTUBE_COOKIES)
YT_MODE                auto | rotate | login (default: auto)
YT_BROWSER_HEADLESS    "1" = headless, default "0" (run under xvfb-run on Linux)

The script never prints cookie values, passwords or tokens.
"""

from __future__ import annotations

import argparse
import base64
import os
import re
import sys
import time
from pathlib import Path

AUTH_COOKIES = {"LOGIN_INFO", "SAPISID", "__Secure-3PSID"}
SIGNIN_URL = (
    "https://accounts.google.com/ServiceLogin?service=youtube&uilel=3"
    "&passive=true&continue=https%3A%2F%2Fwww.youtube.com%2Fsignin"
    "%3Faction_handle_signin%3Dtrue%26app%3Ddesktop%26hl%3Den"
    "%26next%3Dhttps%253A%252F%252Fwww.youtube.com%252F&hl=en&ec=65620"
)
EMAIL_SELECTORS = (
    "input#identifierId",
    'input[name="identifier"]',
    'input[type="email"]',
)
PASSWORD_SELECTORS = (
    'input[type="password"]',
    'input[name="Passwd"]',
    'input[name="password"]',
)
TOTP_SELECTORS = (
    "input#totpPin",
    'input[name="totpPin"]',
    'input[autocomplete="one-time-code"]',
    'input[aria-label*="code" i][type="tel"]',
)


class LoginError(RuntimeError):
    pass


def log(message: str) -> None:
    try:
        print(message, flush=True)
    except Exception:
        pass


def write_summary(lines) -> None:
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if not path:
        return
    try:
        with open(path, "a", encoding="utf-8") as fh:
            fh.write("\n".join(lines) + "\n")
    except OSError:
        pass


# --------------------------------------------------------------------------
# Cookie helpers
# --------------------------------------------------------------------------

def is_youtube_domain(domain: str) -> bool:
    d = (domain or "").lower().lstrip(".")
    return d == "youtube.com" or d.endswith(".youtube.com")


def has_auth(cookies) -> bool:
    return AUTH_COOKIES.issubset({c["name"] for c in cookies})


def normalize_cookie_text(raw: str) -> str:
    """Accept raw Netscape text or a base64-encoded copy of it."""
    if not raw:
        return ""
    s = raw.strip()
    if "Netscape" in s[:200] or "\t" in s:
        return s
    try:
        compact = re.sub(r"\s+", "", s)
        dec = base64.b64decode(compact + "=" * (-len(compact) % 4)).decode("utf-8", "replace")
        if "Netscape" in dec[:200] or "\t" in dec:
            return dec.strip()
    except Exception:
        pass
    return s


def parse_netscape(text: str):
    cookies = []
    for raw in text.splitlines():
        line = raw.rstrip("\r\n")
        if not line.strip():
            continue
        http_only = False
        if line.startswith("#HttpOnly_"):
            http_only = True
            line = line[len("#HttpOnly_"):]
        elif line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 7:
            continue
        domain, _flag, path, secure, expires, name = parts[:6]
        value = "\t".join(parts[6:])
        try:
            exp = int(float(expires)) if expires and expires != "0" else 0
        except ValueError:
            exp = 0
        cookies.append({
            "name": name,
            "value": value,
            "domain": domain,
            "path": path or "/",
            "secure": secure.upper() == "TRUE",
            "httpOnly": http_only,
            "expires": exp,
        })
    return cookies


def clean_cookies(cookies, check_auth: bool = False):
    """Keep unique, unexpired youtube.com cookies."""
    now = time.time()
    dedup = {}
    for c in cookies:
        domain = c.get("domain") or ""
        if not is_youtube_domain(domain):
            continue
        exp = c.get("expires") or 0
        if exp and exp > 0 and exp <= now:
            continue
        key = (domain.lower(), c.get("path") or "/", c["name"])
        dedup[key] = c
    out = sorted(dedup.values(), key=lambda c: (c["domain"], c["name"]))
    if check_auth and not has_auth(out):
        return []
    return out


def to_playwright_cookies(cookies):
    out = []
    for c in cookies:
        item = {
            "name": c["name"],
            "value": c["value"],
            "domain": c["domain"],
            "path": c.get("path") or "/",
            "secure": bool(c.get("secure")),
            "httpOnly": True,
            "sameSite": "None" if c.get("secure") else "Lax",
        }
        if c.get("expires"):
            item["expires"] = float(c["expires"])
        out.append(item)
    return out


def export_from_context(ctx):
    cookies = []
    for c in ctx.cookies():
        domain = c.get("domain") or ""
        if not is_youtube_domain(domain):
            continue
        exp = c.get("expires", -1)
        cookies.append({
            "name": c["name"],
            "value": c["value"],
            "domain": domain,
            "path": c.get("path") or "/",
            "secure": bool(c.get("secure")),
            "httpOnly": bool(c.get("httpOnly")),
            "expires": int(exp) if exp and exp > 0 else 0,
        })
    return clean_cookies(cookies)


def build_netscape(cookies, source: str) -> str:
    lines = [
        "# Netscape HTTP Cookie File",
        f"# Refreshed by GitHub Actions ({source}) - do not share, equals YouTube login.",
    ]
    for c in cookies:
        domain = c["domain"]
        value = str(c["value"]).replace("\t", "").replace("\r", "").replace("\n", "")
        lines.append("\t".join([
            domain,
            "TRUE" if domain.startswith(".") else "FALSE",
            c.get("path") or "/",
            "TRUE" if c.get("secure") else "FALSE",
            str(int(c["expires"]) if c.get("expires") else 0),
            c["name"],
            value,
        ]))
    return "\n".join(lines) + "\n"


# --------------------------------------------------------------------------
# Browser helpers
# --------------------------------------------------------------------------

def launch_browser(p, headless: bool):
    args = [
        "--disable-blink-features=AutomationControlled",
        "--no-sandbox",
        "--disable-dev-shm-usage",
        "--lang=en-US",
    ]
    errors = []
    for channel in ("chrome", None):
        try:
            kwargs = {"headless": headless, "args": args}
            if channel:
                kwargs["channel"] = channel
            return p.chromium.launch(**kwargs)
        except Exception as exc:
            errors.append(f"{channel or 'chromium'}: {str(exc)[:160]}")
    raise RuntimeError("could not launch Chrome/Chromium: " + " | ".join(errors))


def new_context(browser):
    ctx = browser.new_context(
        locale="en-US",
        timezone_id="Asia/Karachi",
        viewport={"width": 1366, "height": 850},
    )
    ctx.add_init_script(
        "Object.defineProperty(navigator, 'webdriver', { get: () => undefined });"
    )
    return ctx


def page_logged_in(page) -> bool:
    try:
        val = page.evaluate(
            "() => (window.ytcfg && typeof ytcfg.get === 'function') ? ytcfg.get('LOGGED_IN') : null"
        )
        if val is True:
            return True
        if val is False:
            return False
    except Exception:
        pass
    try:
        if page.locator("#avatar-btn").count() > 0:
            return True
        if page.locator("a[href*='ServiceLogin']").count() > 0:
            return False
    except Exception:
        pass
    return False


def wait_for_logged_in(page, timeout_ms: int = 20000) -> bool:
    deadline = time.time() + timeout_ms / 1000.0
    while time.time() < deadline:
        if page_logged_in(page):
            return True
        try:
            page.wait_for_timeout(1000)
        except Exception:
            time.sleep(1)
    return page_logged_in(page)


def first_visible(locator, max_scan: int = 8):
    try:
        count = min(locator.count(), max_scan)
    except Exception:
        return None
    for i in range(count):
        el = locator.nth(i)
        try:
            if el.is_visible():
                return el
        except Exception:
            continue
    return None


def visible_locator(page, selectors):
    for sel in selectors:
        try:
            el = first_visible(page.locator(sel), max_scan=4)
        except Exception:
            el = None
        if el is not None:
            return el
    return None


# --------------------------------------------------------------------------
# Rotate existing cookies (no password)
# --------------------------------------------------------------------------

def try_rotate(current_cookies, headless: bool):
    from playwright.sync_api import sync_playwright

    with sync_playwright() as p:
        browser = launch_browser(p, headless)
        try:
            ctx = new_context(browser)
            ctx.add_cookies(to_playwright_cookies(current_cookies))
            page = ctx.new_page()
            page.goto("https://www.youtube.com/", wait_until="domcontentloaded", timeout=60000)
            ok = wait_for_logged_in(page, 15000)
            if ok:
                page.wait_for_timeout(5000)  # give Google's cookie rotation time
            cookies = clean_cookies(export_from_context(ctx), check_auth=True)
            if ok and cookies:
                return True, cookies, "rotated existing cookies"
            return False, [], "YouTube did not accept the current cookies (logged out)"
        finally:
            browser.close()


# --------------------------------------------------------------------------
# Google login with email/password (+ TOTP)
# --------------------------------------------------------------------------

def try_login(email: str, password: str, totp_secret: str, headless: bool):
    from playwright.sync_api import sync_playwright

    pyotp = None
    if totp_secret:
        import pyotp

    with sync_playwright() as p:
        browser = launch_browser(p, headless)
        try:
            ctx = new_context(browser)
            page = ctx.new_page()
            page.goto(SIGNIN_URL, wait_until="domcontentloaded", timeout=60000)

            email_el = None
            for _ in range(30):
                email_el = visible_locator(page, EMAIL_SELECTORS)
                if email_el is not None:
                    break
                page.wait_for_timeout(500)
            if email_el is None:
                raise LoginError("Google sign-in page did not show the email field")
            email_el.click()
            email_el.fill(email)
            page.keyboard.press("Enter")

            pw_el = None
            deadline = time.time() + 45
            while time.time() < deadline:
                page.wait_for_timeout(700)
                pw_el = visible_locator(page, PASSWORD_SELECTORS)
                if pw_el is not None:
                    break
                try:
                    text = (page.locator("body").inner_text(timeout=3000) or "").lower()
                except Exception:
                    text = ""
                if "couldn't find your google account" in text or "couldn\u2019t find your google account" in text:
                    raise LoginError("Google says the account email was not found")
                if "browser or app may not be secure" in text:
                    raise LoginError("Google blocked the sign-in ('browser or app may not be secure')")
            if pw_el is None:
                raise LoginError("Google sign-in page did not show the password field (CAPTCHA or blocked?)")
            pw_el.click()
            pw_el.fill(password)
            page.keyboard.press("Enter")

            last_totp = None
            for _step in range(45):
                page.wait_for_timeout(1500)
                url = page.url.lower()
                if "youtube.com" in url and "accounts.google.com" not in url:
                    break
                try:
                    body = page.locator("body").inner_text(timeout=4000) or ""
                except Exception:
                    body = ""
                low = body.lower()

                if "browser or app may not be secure" in low or "couldn't sign you in" in low:
                    raise LoginError("Google blocked the sign-in ('browser or app may not be secure')")
                if any(s in low for s in (
                    "unusual traffic", "type the text you hear or see",
                    "verify that you're not a robot", "verify that you\u2019re not a robot",
                    "recaptcha",
                )):
                    raise LoginError("Google requires a CAPTCHA / robot check for this login")
                if any(s in low for s in (
                    "check your phone", "tap yes", "open the notification",
                    "notification on your phone", "check your device",
                    "tap the number", "sending a notification",
                )):
                    raise LoginError(
                        "Google is asking for phone/device approval; configure an authenticator app (TOTP) and YT_TOTP_SECRET"
                    )

                totp_el = visible_locator(page, TOTP_SELECTORS) if totp_secret else None
                if totp_el is not None and pyotp is not None:
                    code = pyotp.TOTP(totp_secret).now()
                    if last_totp != code:
                        totp_el.click()
                        totp_el.fill(code)
                        page.keyboard.press("Enter")
                        last_totp = code
                        log("Submitted authenticator (TOTP) code")
                    continue

                clicked = False
                if totp_secret:
                    for pattern in ("authenticator", "verification code", "get a verification code"):
                        try:
                            loc = page.get_by_text(re.compile(pattern, re.I))
                        except Exception:
                            continue
                        el = first_visible(loc, max_scan=10)
                        if el is not None:
                            try:
                                el.click(timeout=5000)
                                log(f"Selected verification option ({pattern})")
                                clicked = True
                                break
                            except Exception:
                                continue
                    if not clicked:
                        try:
                            loc = page.get_by_text(re.compile(r"try another way|more options|other ways", re.I))
                        except Exception:
                            loc = None
                        el = first_visible(loc, max_scan=6) if loc is not None else None
                        if el is not None:
                            try:
                                el.click(timeout=5000)
                                log("Opened 'Try another way'")
                                clicked = True
                            except Exception:
                                pass
                if clicked:
                    page.wait_for_timeout(1000)
                    continue

                for label in (
                    "Continue", "Next", "Confirm", "I agree", "I understand",
                    "Accept all", "Allow", "Not now", "No thanks", "Skip", "Done",
                    "Yes, I'm in", "Yes", "Got it", "OK",
                ):
                    try:
                        loc = page.get_by_role("button", name=re.compile(rf"^\s*{re.escape(label)}\s*$", re.I))
                    except Exception:
                        continue
                    el = first_visible(loc, max_scan=4)
                    if el is not None:
                        try:
                            el.click(timeout=5000)
                            log(f"Clicked '{label}'")
                            clicked = True
                            break
                        except Exception:
                            continue
                if not clicked:
                    page.wait_for_timeout(1000)

            page.goto("https://www.youtube.com/", wait_until="domcontentloaded", timeout=60000)
            page.wait_for_timeout(3000)
            for label in ("Accept all", "Reject all"):
                try:
                    loc = page.get_by_role("button", name=re.compile(rf"^\s*{re.escape(label)}\s*$", re.I))
                except Exception:
                    continue
                el = first_visible(loc, max_scan=4)
                if el is not None:
                    try:
                        el.click(timeout=4000)
                        page.wait_for_timeout(1500)
                    except Exception:
                        pass
            ok = wait_for_logged_in(page, 15000)
            cookies = clean_cookies(export_from_context(ctx), check_auth=True)
            if ok and cookies:
                return True, cookies, "signed in with Google account"
            return False, [], "login flow finished but YouTube is still signed out"
        finally:
            browser.close()


# --------------------------------------------------------------------------
# Update GitHub Actions secret
# --------------------------------------------------------------------------

def update_secret(cookie_text: str) -> None:
    import requests
    from nacl import encoding as nacl_encoding
    from nacl import public as nacl_public

    repo = os.environ.get("GITHUB_REPOSITORY", "")
    token = os.environ.get("GH_PAT", "")
    name = os.environ.get("YT_COOKIE_SECRET_NAME", "YOUTUBE_COOKIES")
    if not repo:
        raise RuntimeError("GITHUB_REPOSITORY is not set")
    if not token:
        raise RuntimeError("GH_PAT secret is not configured")

    api = f"https://api.github.com/repos/{repo}/actions/secrets"
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "stream-recorder-cookie-refresh",
    }
    r = requests.get(f"{api}/public-key", headers=headers, timeout=30)
    if r.status_code != 200:
        raise RuntimeError(f"GET public key failed ({r.status_code}): {r.text[:200]}")
    key_data = r.json()
    public_key = nacl_public.PublicKey(key_data["key"].encode("utf-8"), nacl_encoding.Base64Encoder())
    sealed = nacl_public.SealedBox(public_key).encrypt(cookie_text.encode("utf-8"))
    encrypted = base64.b64encode(sealed).decode("ascii")
    r = requests.put(
        f"{api}/{name}",
        headers=headers,
        json={"encrypted_value": encrypted, "key_id": key_data["key_id"]},
        timeout=30,
    )
    if r.status_code not in (201, 204):
        raise RuntimeError(f"Updating secret {name} failed ({r.status_code}): {r.text[:200]}")
    log(f"Updated GitHub secret {name} in {repo}")


# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------

def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--mode", choices=("auto", "rotate", "login"), default=None)
    parser.add_argument("--headless", action="store_true", help="run Chrome headless")
    parser.add_argument("--out", default=None, help="also write cookies to this local path")
    parser.add_argument("--no-update", action="store_true", help="do not update the GitHub secret")
    args = parser.parse_args()

    mode = args.mode or os.environ.get("YT_MODE") or "auto"
    headless = args.headless or os.environ.get("YT_BROWSER_HEADLESS", "0") == "1"
    email = os.environ.get("YT_EMAIL", "").strip()
    password = os.environ.get("YT_PASSWORD", "")
    totp_secret = re.sub(r"\s+", "", os.environ.get("YT_TOTP_SECRET", "")).upper()
    secret_name = os.environ.get("YT_COOKIE_SECRET_NAME", "YOUTUBE_COOKIES")

    log(f"Mode: {mode} | headless: {headless}")
    current = clean_cookies(parse_netscape(normalize_cookie_text(os.environ.get("YOUTUBE_COOKIES", ""))))
    log(f"Secret {secret_name}: {len(current)} youtube.com cookies, logged-in cookies present: {has_auth(current)}")

    cookies = None
    source = None

    if mode in ("auto", "rotate"):
        if has_auth(current):
            log("Trying to rotate existing cookies in Chrome (no password)...")
            try:
                ok, rotated, note = try_rotate(current, headless)
            except Exception as exc:
                ok, rotated, note = False, [], f"rotation error: {type(exc).__name__}: {str(exc)[:200]}"
            if ok:
                cookies, source = rotated, "rotate"
                log(f"Rotation succeeded: {len(cookies)} youtube.com cookies")
            else:
                log(f"Rotation failed: {note}")
        else:
            log("No logged-in cookies in the secret; skipping rotation.")

    if cookies is None and mode in ("auto", "login"):
        if email and password:
            log("Trying Google login with YT_EMAIL / YT_PASSWORD...")
            try:
                ok, logged, note = try_login(email, password, totp_secret, headless)
            except Exception as exc:
                ok, logged, note = False, [], f"login error: {type(exc).__name__}: {str(exc)[:250]}"
            if ok:
                cookies, source = logged, "login"
                log(f"Login succeeded: {len(cookies)} youtube.com cookies")
            else:
                log(f"Login failed: {note}")
        else:
            log("YT_EMAIL / YT_PASSWORD secrets are not configured; cannot log in.")

    if cookies is None:
        log("ERROR: could not obtain fresh YouTube cookies. The existing secret was not changed.")
        write_summary([
            "### YouTube cookie refresh failed",
            f"- Mode: `{mode}`",
            "- The `YOUTUBE_COOKIES` secret was left unchanged.",
            "- Fix: run the workflow manually with mode `login` (needs `YT_EMAIL`, `YT_PASSWORD`, `YT_TOTP_SECRET`) or re-export cookies locally.",
        ])
        return 1

    new_text = build_netscape(cookies, source)
    log(f"Prepared {len(cookies)} youtube.com cookies (source: {source})")

    if args.out:
        out_path = Path(args.out)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(new_text, encoding="utf-8", newline="\n")
        log(f"Wrote local test copy: {out_path}")

    if not args.no_update:
        try:
            update_secret(new_text)
        except Exception as exc:
            log(f"ERROR: {type(exc).__name__}: {str(exc)[:300]}")
            write_summary([
                "### YouTube cookie refresh failed at GitHub secret update",
                f"- Source: `{source}` ({len(cookies)} cookies)",
                f"- Error: `{type(exc).__name__}`",
            ])
            return 1

    expiries = [c["expires"] for c in cookies if c.get("expires")]
    earliest = time.strftime("%Y-%m-%d", time.gmtime(min(expiries))) if expiries else "n/a"
    log(f"Done. Earliest cookie expiry: {earliest}")
    write_summary([
        "### YouTube cookies refreshed",
        f"- Source: `{source}`",
        f"- Cookies: {len(cookies)}",
        f"- Earliest expiry: {earliest}",
        f"- Secret updated: {'no (test run)' if args.no_update else 'yes'}",
    ])
    return 0


if __name__ == "__main__":
    sys.exit(main())
