#!/usr/bin/env python3
"""Forward channel videos to the filestream bot and store Stream links.

For every recording in data/recordings.json that has a telegram_link but no
filestream_url, forward that channel message to @streamfilebytebot using the
existing Telegram user session (GitHub secrets, never printed), collect the
bot's Stream link reply, verify it answers an HTTP Range request with 206,
and only then store it as filestream_url. Idempotent: recordings that
already have filestream_url are skipped. Paced for flood limits; on
FloodWait it stops and keeps partial progress (index is saved after each
success). Failures never delete anything.
"""

import json
import os
import re
import sys
import time
import urllib.request

BOT = os.environ.get("FILESTREAM_BOT", "@streamfilebytebot")
INDEX = os.environ.get("RECORDINGS_INDEX", "data/recordings.json")
PACE_SEC = float(os.environ.get("FILESTREAM_PACE_SEC", "6"))
REPLY_WAIT_SEC = int(os.environ.get("FILESTREAM_REPLY_WAIT_SEC", "90"))

URL_RE = re.compile(r"https?://[^\s<>\"')\]]+")
TG_LINK_RE = re.compile(r"t\.me/c/(\d+)/(\d+)")


def parse_telegram_link(link):
    """Return (channel_id, message_id) from a t.me/c/<id>/<msg> link."""
    m = TG_LINK_RE.search(link or "")
    if not m:
        return None
    return int(f"-100{m.group(1)}"), int(m.group(2))


def extract_stream_url(texts):
    """Pick the Stream link from candidate (label, url) pairs / raw texts.

    Prefers a URL labelled 'stream' or on a workers.dev host; ignores
    t.me links. Returns None when nothing usable is present.
    """
    candidates = []
    for item in texts or []:
        if isinstance(item, tuple):
            label, url = item
            if url:
                candidates.append((label or "", url.strip()))
        elif item:
            for url in URL_RE.findall(str(item)):
                candidates.append(("", url.rstrip(".,;")))
    candidates = [(l, u) for l, u in candidates if "t.me/" not in u]
    if not candidates:
        return None
    for label, url in candidates:
        if "stream" in label.lower() or "workers.dev" in url:
            return url
    return candidates[0][1]


def message_candidates(msg):
    """Collect (label, url) pairs and texts from a Pyrogram message."""
    out = []
    for attr in ("text", "caption"):
        val = getattr(msg, attr, None)
        if val:
            out.append(val)
    markup = getattr(msg, "reply_markup", None)
    keyboard = getattr(markup, "inline_keyboard", None) or []
    for row in keyboard:
        for btn in row:
            url = getattr(btn, "url", None)
            if url:
                out.append((getattr(btn, "text", "") or "", url))
    for attr in ("entities", "caption_entities"):
        for ent in getattr(msg, attr, None) or []:
            url = getattr(ent, "url", None)
            if url:
                out.append(("", url))
    return out


def verify_range(url, opener=None):
    """True only when a Range GET answers HTTP 206."""
    req = urllib.request.Request(url, headers={"Range": "bytes=0-1023",
                                                "User-Agent": "Mozilla/5.0"})
    open_fn = opener or urllib.request.urlopen
    try:
        with open_fn(req, timeout=30) as resp:
            resp.read(1024)
            return getattr(resp, "status", None) == 206
    except Exception as e:  # noqa: BLE001 - report class only
        print(f"  verify failed ({type(e).__name__})", flush=True)
        return False


def todo_recordings(recs, only_video_id=""):
    """Recordings needing a filestream link (idempotent skip)."""
    out = []
    for r in recs:
        if only_video_id and r.get("video_id") != only_video_id:
            continue
        if r.get("filestream_url"):
            continue
        if parse_telegram_link(r.get("telegram_link") or ""):
            out.append(r)
    return out


def save_index(recs, path=INDEX):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(recs, f, indent=2)
    os.replace(tmp, path)


def wait_for_stream_url(app, bot_id, after_msg_id):
    deadline = time.time() + REPLY_WAIT_SEC
    while time.time() < deadline:
        try:
            for msg in app.get_chat_history(bot_id, limit=10):
                if msg.id <= after_msg_id:
                    continue
                if getattr(getattr(msg, "from_user", None), "is_bot", False) or \
                        getattr(msg, "outgoing", False) is False:
                    url = extract_stream_url(message_candidates(msg))
                    if url:
                        return url
        except Exception as e:  # noqa: BLE001
            print(f"  history poll error ({type(e).__name__})", flush=True)
        time.sleep(3)
    return None


def main():
    only = sys.argv[1] if len(sys.argv) > 1 else os.environ.get("TARGET_VIDEO_ID", "")
    api_id = os.environ.get("TELEGRAM_API_ID", "")
    api_hash = os.environ.get("TELEGRAM_API_HASH", "")
    # A bot session cannot message another bot (USER_IS_BOT); forwarding to
    # the filestream bot needs a USER session. Prefer it when provided.
    session = (os.environ.get("TELEGRAM_USER_SESSION_STRING", "")
               or os.environ.get("TELEGRAM_SESSION_STRING", ""))
    if not all([api_id, api_hash, session]):
        print("Telegram credentials not set, skipping filestream links")
        return 0

    with open(INDEX) as f:
        recs = json.load(f)
    todo = todo_recordings(recs, only)
    print(f"Filestream: {len(todo)} recording(s) need a link "
          f"({len(recs)} total, idempotent skip for existing)")
    if not todo:
        return 0

    try:
        import pyrogram.utils
        pyrogram.utils.MIN_CHANNEL_ID = -100999999999999
    except ImportError:
        pass
    from pyrogram import Client
    from pyrogram.errors import FloodWait

    app = Client("stream_archive", api_id=int(api_id), api_hash=api_hash,
                 session_string=session, in_memory=True)
    app.start()
    done = failed = 0
    try:
        me = app.get_me()
        if getattr(me, "is_bot", False):
            print("BLOCKED: Telegram session is a BOT account; Telegram "
                  "forbids bot-to-bot messages (USER_IS_BOT), so channel "
                  "videos cannot be forwarded to the filestream bot with "
                  "this session. Add a user session as "
                  "TELEGRAM_USER_SESSION_STRING secret to enable this step. "
                  "No links changed.")
            return 0
        bot = app.get_chat(BOT)
        print(f"Filestream bot resolved: @{bot.username} (id {bot.id})")
        try:
            app.send_message(bot.id, "/start")
            time.sleep(3)
        except FloodWait as e:
            print(f"FloodWait on /start: {e.value}s - stopping, partial kept")
            return 0
        except Exception as e:  # noqa: BLE001 - /start is best-effort
            print(f"/start failed ({type(e).__name__}), continuing")
        for i, rec in enumerate(todo):
            vid = rec.get("video_id")
            channel_id, msg_id = parse_telegram_link(rec["telegram_link"])
            try:
                fwd = app.forward_messages(bot.id, channel_id, msg_id)
                if isinstance(fwd, list):
                    fwd = fwd[0]
                url = wait_for_stream_url(app, bot.id, fwd.id)
            except FloodWait as e:
                print(f"FloodWait {e.value}s at {vid} - stopping, "
                      f"{done} done kept, rest next run")
                break
            except Exception as e:  # noqa: BLE001
                failed += 1
                print(f"  {vid}: forward failed ({type(e).__name__}: {e})")
                continue
            if not url:
                failed += 1
                print(f"  {vid}: no Stream link reply within {REPLY_WAIT_SEC}s")
                continue
            if not verify_range(url):
                failed += 1
                print(f"  {vid}: link did not verify 206, not stored: {url}")
                continue
            rec["filestream_url"] = url
            save_index(recs)
            done += 1
            print(f"  {vid}: filestream_url verified 206 -> {url}")
            if i + 1 < len(todo):
                time.sleep(PACE_SEC)
    finally:
        try:
            app.stop()
        except Exception:  # noqa: BLE001
            pass
    print(f"Filestream summary: {done} mapped+verified, {failed} failed, "
          f"{len(todo) - done - failed} not attempted")
    return 0


if __name__ == "__main__":
    sys.exit(main())
