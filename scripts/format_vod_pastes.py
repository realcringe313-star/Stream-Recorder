#!/usr/bin/env python3
"""Publish the VOD-only MEGA archive catalog to Rentry and Pastebin.

Reads from VOD_LOCAL_INDEX (/tmp/vod_mega_archive.json) or data/vod_mega_archive.json.
Never touches the main recordings.json index or its Rentry page.
"""

import http.cookiejar
import json
import os
import re
import urllib.parse
import urllib.request
from pathlib import Path

from format_and_upload_pastes import upload_to_pastebin

VOD_RENTRY_SLUG = os.environ.get("VOD_RENTRY_SLUG", "tml-vod-index")
VOD_RENTRY_EDIT_CODE = os.environ.get("VOD_RENTRY_EDIT_CODE", "tml-vod-2026")


def load_vod_records() -> list[dict]:
    repo_dir = Path(__file__).resolve().parent.parent
    candidates = [
        Path(os.environ.get("VOD_LOCAL_INDEX", "/tmp/vod_mega_archive.json")),
        repo_dir / "data" / "vod_mega_archive.json",
    ]
    for p in candidates:
        if p.is_file() and p.stat().st_size > 0:
            data = json.loads(p.read_text(encoding="utf-8"))
            if isinstance(data, list):
                return data
    return []


def format_vod_catalog(recs: list[dict]) -> str:
    lines = [
        "# The Muslim Lantern — VOD-Only MEGA Archive",
        f"**Total VOD Backups:** {len(recs)}  ",
        "**Storage:** Dedicated `rclone` MEGA Pool (`The_Muslim_Lantern_VODs`) — VOD backups only  ",
        "",
        "---",
        "",
    ]
    for i, r in enumerate(recs, 1):
        title = r.get("title", "Live Stream VOD")
        date = r.get("date", "")
        dur = r.get("duration_fmt", "N/A")
        size = r.get("size_human", "N/A")
        vid = r.get("video_id", "")
        bucket = r.get("mega_bucket", "")
        file_link = r.get("mega_file_link", "")
        folder_link = r.get("mega_folder_link", "")
        lines.append(f"### {i}. {title}")
        lines.append(f"- **Date:** `{date}` | **Duration:** `{dur}` | **Size:** `{size}` | **Bucket:** `{bucket}`")
        if vid:
            lines.append(f"- **Original YouTube:** https://www.youtube.com/watch?v={vid}")
        if file_link:
            lines.append(f"- **MEGA VOD File:** {file_link}")
        if folder_link:
            lines.append(f"- **MEGA VOD Folder:** {folder_link}")
        lines.extend(["", "---", ""])
    return "\n".join(lines)


def publish_rentry(text: str, slug: str = VOD_RENTRY_SLUG, edit_code: str = VOD_RENTRY_EDIT_CODE) -> str:
    cj = http.cookiejar.CookieJar()
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cj))

    def _post(url: str, fields: dict) -> str:
        resp = opener.open(urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"}), timeout=20)
        page = resp.read().decode("utf-8", errors="replace")
        m = re.search(r'name="csrfmiddlewaretoken" value="([^"]+)"', page)
        if not m:
            raise ValueError(f"No CSRF token on {url}")
        payload = {"csrfmiddlewaretoken": m.group(1), **fields}
        req = urllib.request.Request(
            url,
            data=urllib.parse.urlencode(payload).encode("utf-8"),
            headers={"User-Agent": "Mozilla/5.0", "Referer": url, "Origin": "https://rentry.co"},
        )
        out = opener.open(req, timeout=20)
        return out.geturl()

    # Try editing existing page first; if missing, create it once.
    edit_url = f"https://rentry.co/{slug}/edit"
    try:
        _post(edit_url, {"text": text, "edit_code": edit_code, "update_secret_metadata": "false"})
        return f"https://rentry.co/{slug}"
    except Exception:
        _post("https://rentry.co/", {"text": text, "edit_code": edit_code, "url": slug})
        return f"https://rentry.co/{slug}"


def main() -> int:
    recs = load_vod_records()
    if not recs:
        print("No VOD records found yet; skipping Rentry/Pastebin update.")
        return 0

    content = format_vod_catalog(recs)
    try:
        r_url = publish_rentry(content)
        print(f"Rentry VOD Index: {r_url}")
    except Exception as exc:
        print(f"Rentry VOD error: {exc}")

    pb_key = os.environ.get("PASTEBIN_API_KEY", "").strip()
    if pb_key:
        try:
            pb_url = upload_to_pastebin(pb_key, content, paste_name="The Muslim Lantern VOD-Only MEGA Archive")
            print(f"Pastebin VOD Index: {pb_url}")
        except Exception as exc:
            print(f"Pastebin VOD error: {exc}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
