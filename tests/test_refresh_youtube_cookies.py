#!/usr/bin/env python3
"""Offline tests for scripts/refresh_youtube_cookies.py (dummy cookies only)."""

import base64
import importlib.util
import os
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location(
    "refresh_youtube_cookies",
    os.path.join(ROOT, "scripts", "refresh_youtube_cookies.py"),
)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

NOW = int(time.time())
DAY = 86400
AUTH_NAMES = ("LOGIN_INFO", "SAPISID", "__Secure-3PSID")


def cookies_text(expiry, include_auth=True, extra=True):
    lines = ["# Netscape HTTP Cookie File"]
    if include_auth:
        for name in AUTH_NAMES:
            lines.append(f".youtube.com\tTRUE\t/\tTRUE\t{expiry}\t{name}\tdummy-{name}")
    if extra:
        lines.append(f".youtube.com\tTRUE\t/\tTRUE\t{expiry + 400 * DAY}\tPREF\tdummy")
    return "\n".join(lines) + "\n"


def test_normalize_cookie_text_plain_and_base64():
    raw = cookies_text(NOW + 30 * DAY)
    assert mod.normalize_cookie_text(raw) == raw.strip()
    encoded = base64.b64encode(raw.encode()).decode()
    assert mod.normalize_cookie_text(encoded) == raw.strip()
    assert mod.normalize_cookie_text("") == ""


def test_parse_netscape_handles_httponly_and_tabs():
    text = (
        "# Netscape HTTP Cookie File\n"
        f"#HttpOnly_.youtube.com\tTRUE\t/\tTRUE\t{NOW + DAY}\tSID\tvalue\twith-tab\n"
        ".youtube.com\tTRUE\t/\tTRUE\t0\tYSC\tabc\n"
    )
    cookies = mod.parse_netscape(text)
    assert len(cookies) == 2
    sid = cookies[0]
    assert sid["name"] == "SID"
    assert sid["httpOnly"] is True
    assert sid["value"] == "value\twith-tab"
    assert cookies[1]["expires"] == 0


def test_clean_filters_domain_expiry_and_requires_auth():
    raw = cookies_text(NOW + 30 * DAY, include_auth=False, extra=False)
    raw += f".youtube.com\tTRUE\t/\tTRUE\t{NOW - DAY}\tOLD\tdummy\n"
    raw += f".example.com\tTRUE\t/\tTRUE\t{NOW + 30 * DAY}\tNOTYT\tdummy\n"
    for name in AUTH_NAMES:
        raw += f".youtube.com\tTRUE\t/\tTRUE\t{NOW + 30 * DAY}\t{name}\tdummy\n"
    cookies = mod.clean_cookies(mod.parse_netscape(raw), check_auth=True)
    names = {c["name"] for c in cookies}
    assert names == set(AUTH_NAMES)
    assert "OLD" not in names and "NOTYT" not in names

    without_auth = mod.parse_netscape(cookies_text(NOW + 30 * DAY, include_auth=False, extra=True))
    assert mod.clean_cookies(without_auth, check_auth=True) == []
    assert not mod.has_auth(without_auth)


def test_build_netscape_roundtrip():
    cookies = mod.clean_cookies(mod.parse_netscape(cookies_text(NOW + 30 * DAY)))
    text = mod.build_netscape(cookies, "rotate")
    assert text.startswith("# Netscape HTTP Cookie File\n")
    parsed = mod.parse_netscape(text)
    assert {c["name"] for c in parsed} == {c["name"] for c in cookies}
    assert mod.has_auth(parsed)


def test_playwright_cookie_conversion():
    cookies = mod.clean_cookies(mod.parse_netscape(cookies_text(NOW + 30 * DAY)))
    pw = mod.to_playwright_cookies(cookies)
    assert len(pw) == len(cookies)
    for item in pw:
        assert item["httpOnly"] is True
        assert item["sameSite"] == "None"
        assert item["expires"] > NOW


def test_export_from_context_filters_youtube():
    class FakeContext:
        def cookies(self):
            return [
                {
                    "name": "SID", "value": "v", "domain": ".youtube.com", "path": "/",
                    "secure": True, "httpOnly": True, "expires": NOW + DAY,
                },
                {
                    "name": "OTHER", "value": "v", "domain": ".example.com", "path": "/",
                    "secure": False, "httpOnly": False, "expires": -1,
                },
            ]

    exported = mod.export_from_context(FakeContext())
    assert [c["name"] for c in exported] == ["SID"]
    assert exported[0]["expires"] == NOW + DAY


def test_is_youtube_domain():
    assert mod.is_youtube_domain("youtube.com")
    assert mod.is_youtube_domain(".youtube.com")
    assert mod.is_youtube_domain("www.youtube.com")
    assert not mod.is_youtube_domain("notyoutube.com")
    assert not mod.is_youtube_domain("example.com")
