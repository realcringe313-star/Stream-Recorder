#!/usr/bin/env python3
"""Resilient YouTube Live Chat recorder using YouTube Innertube API.

Captures live chat messages in real time while a stream is running and appends
normalized compact JSON Lines (``{"t": sec, "a": author, "m": message}``) after
every poll batch so nothing is lost even if the process is killed abruptly.

Unlike ``chat-downloader`` (unmaintained since 2023), this uses YouTube's
``/youtubei/v1/live_chat/get_live_chat`` endpoint directly with Python's
standard library, handles EU/WARP consent cookies, recovers from transient HTTP
errors by refreshing the continuation token, and deduplicates messages by ID.
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import http.cookiejar
import json
import os
import re
import signal
import sys
import time
import urllib.error
import urllib.request
from typing import Any


USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) "
    "Chrome/131.0.0.0 Safari/537.36"
)
DEFAULT_CLIENT_VERSION = "2.20261203.03.00"
DEFAULT_SOCS_COOKIE = "CAESEwgDEgk0ODE3Nzk3MjQaAmVuIAEaBgiA_LyaBg"

_STOP = False


def _handle_signal(_signum: int, _frame: Any) -> None:
    global _STOP
    _STOP = True


def extract_video_id(url_or_id: str) -> str:
    """Extract the 11-char YouTube video ID from a URL or bare ID."""
    m = re.findall(r"[A-Za-z0-9_-]{11}", url_or_id or "")
    return m[-1] if m else ""


def build_opener(cookies_path: str | None) -> urllib.request.OpenerDirector:
    """Build an urllib opener with consent defaults and optional Netscape jar."""
    jar = http.cookiejar.MozillaCookieJar()
    if cookies_path and os.path.isfile(cookies_path) and os.path.getsize(cookies_path) > 0:
        try:
            jar.load(cookies_path, ignore_discard=True, ignore_expires=True)
        except Exception as exc:
            print(f"[live_chat] warning: could not load cookies ({exc})", file=sys.stderr)
    return urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))


def _default_headers(extra: dict[str, str] | None = None) -> dict[str, str]:
    headers = {
        "User-Agent": USER_AGENT,
        "Accept-Language": "en-US,en;q=0.9",
        "Cookie": f"CONSENT=YES+cb; SOCS={DEFAULT_SOCS_COOKIE}",
    }
    if extra:
        headers.update(extra)
    return headers


def _extract_runs_text(obj: Any) -> str:
    """Flatten YouTube ``runs`` / ``simpleText`` / string fields cleanly."""
    if obj is None:
        return ""
    if isinstance(obj, str):
        return obj
    if isinstance(obj, list):
        return "".join(_extract_runs_text(item) for item in obj)
    if isinstance(obj, dict):
        if "runs" in obj and isinstance(obj["runs"], list):
            parts: list[str] = []
            for run in obj["runs"]:
                if not isinstance(run, dict):
                    continue
                if "text" in run:
                    parts.append(str(run["text"]))
                elif "emoji" in run and isinstance(run["emoji"], dict):
                    emoji = run["emoji"]
                    shortcuts = emoji.get("shortcuts") or []
                    if shortcuts:
                        parts.append(str(shortcuts[0]))
                    elif emoji.get("emojiId"):
                        parts.append(str(emoji["emojiId"]))
            return "".join(parts)
        if "simpleText" in obj:
            return str(obj["simpleText"])
        if "content" in obj:
            return str(obj["content"])
    return ""


def _parse_iso_epoch_sec(ts: str) -> float | None:
    try:
        dt = datetime.fromisoformat(ts.replace("Z", "+00:00"))
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt.timestamp()
    except Exception:
        return None


def parse_watch_bootstrap(html: str) -> dict[str, Any]:
    """Extract Innertube key, client version, start epoch, and liveChat continuation."""
    key_m = re.search(r'"INNERTUBE_API_KEY"\s*:\s*"([^"]+)"', html)
    ver_m = re.search(r'"clientVersion"\s*:\s*"([^"]+)"', html)
    start_m = re.search(r'"startTimestamp"\s*:\s*"([^"]+)"', html)

    # Prefer continuation inside liveChatRenderer, falling back to any chat continuation.
    lc_m = re.search(r'"liveChatRenderer"\s*:\s*\{.*?"continuation"\s*:\s*"([^"]+)"', html, re.S)
    cont = lc_m.group(1) if lc_m else ""
    if not cont:
        for cand in re.findall(r'"continuation"\s*:\s*"([^"]{24,})"', html):
            if "0ofMyA" in cand or "op2w" in cand:
                cont = cand
                break

    unavailable_reason = ""
    if re.search(r'"status"\s*:\s*"LOGIN_REQUIRED"|Sign in to confirm', html, re.I):
        unavailable_reason = "login_required"
    elif re.search(r'Private video|This video is private|"isPrivate"\s*:\s*true', html, re.I):
        unavailable_reason = "private"
    elif re.search(r'Video unavailable|This video is unavailable', html, re.I):
        unavailable_reason = "unavailable"

    start_epoch = _parse_iso_epoch_sec(start_m.group(1)) if start_m else None
    return {
        "api_key": key_m.group(1) if key_m else "",
        "client_version": ver_m.group(1) if ver_m else DEFAULT_CLIENT_VERSION,
        "continuation": cont,
        "start_epoch": start_epoch,
        "unavailable_reason": unavailable_reason,
    }


def _find_renderer(node: Any, depth: int = 0) -> tuple[str, dict[str, Any]] | None:
    if not isinstance(node, dict) or depth > 5:
        return None
    for key, kind in (
        ("liveChatPaidMessageRenderer", "paid"),
        ("liveChatPaidStickerRenderer", "paid"),
        ("liveChatMembershipItemRenderer", "member"),
        ("liveChatSponsorshipsGiftPurchaseAnnouncementRenderer", "member"),
        ("liveChatTextMessageRenderer", "text"),
        ("giftMessageViewModel", "paid"),
    ):
        val = node.get(key)
        if isinstance(val, dict):
            return kind, val
    for wrap_key in ("addChatItemAction", "item", "header"):
        if wrap_key in node:
            found = _find_renderer(node[wrap_key], depth + 1)
            if found:
                return found
    return None


def normalize_action(
    action: dict[str, Any],
    start_epoch: float | None,
    cursor_sec: float,
) -> tuple[str | None, dict[str, Any] | None, float, float | None]:
    """Convert one Innertube chat action into ``(msg_id, compact_row, new_cursor, new_start)``."""
    replay = action.get("replayChatItemAction") if isinstance(action.get("replayChatItemAction"), dict) else None
    picked = _find_renderer(action)
    if not picked and replay:
        for sub in replay.get("actions") or []:
            picked = _find_renderer(sub)
            if picked:
                break
    if not picked:
        return None, None, cursor_sec, start_epoch

    kind, rend = picked
    msg_id = str(rend.get("id") or "")

    offset_msec = action.get("videoOffsetTimeMsec") or (replay.get("videoOffsetTimeMsec") if replay else None) or rend.get("videoOffsetTimeMsec")
    t_sec: float | None = None
    if offset_msec is not None:
        try:
            t_sec = max(0.0, int(offset_msec) / 1000.0)
        except Exception:
            t_sec = None

    if t_sec is None and rend.get("timestampUsec") is not None:
        try:
            msg_epoch = int(rend["timestampUsec"]) / 1_000_000.0
            if start_epoch is None:
                start_epoch = msg_epoch
            t_sec = max(0.0, msg_epoch - start_epoch)
        except Exception:
            t_sec = None

    if t_sec is None:
        t_sec = cursor_sec
    t_sec = round(max(0.0, t_sec), 1)
    new_cursor = max(cursor_sec, t_sec)

    author = _extract_runs_text(rend.get("authorName")).strip()
    if kind == "paid":
        amount = _extract_runs_text(rend.get("purchaseAmountText"))
        msg = _extract_runs_text(rend.get("message")) or _extract_runs_text(rend.get("text")) or amount or "sent a Super Chat"
        row: dict[str, Any] = {"t": t_sec, "a": author, "m": msg, "p": amount, "k": "super"}
        return msg_id or None, row, new_cursor, start_epoch

    if kind == "member":
        msg = (
            _extract_runs_text(rend.get("message"))
            or _extract_runs_text(rend.get("headerPrimaryText"))
            or _extract_runs_text(rend.get("headerSubtext"))
            or "joined the members"
        )
        row = {"t": t_sec, "a": author, "m": msg, "k": "member"}
        return msg_id or None, row, new_cursor, start_epoch

    msg = _extract_runs_text(rend.get("message"))
    if not msg:
        return msg_id or None, None, new_cursor, start_epoch
    return msg_id or None, {"t": t_sec, "a": author, "m": msg}, new_cursor, start_epoch


def extract_next_continuation(live_chat_cont: dict[str, Any]) -> tuple[str, float]:
    """Return ``(continuation_token, poll_delay_sec)`` from Innertube response."""
    for entry in live_chat_cont.get("continuations") or []:
        if not isinstance(entry, dict):
            continue
        for ckey in (
            "invalidationContinuationData",
            "timedContinuationData",
            "liveChatReplayContinuationData",
            "reloadContinuationData",
        ):
            data = entry.get(ckey)
            if isinstance(data, dict) and data.get("continuation"):
                timeout_ms = int(data.get("timeoutMs") or 3000)
                delay = max(1.0, min(10.0, timeout_ms / 1000.0))
                return str(data["continuation"]), delay
    return "", 5.0


def fetch_bootstrap(opener: urllib.request.OpenerDirector, video_id: str) -> dict[str, Any]:
    """Fetch watch page (and /live_chat fallback) to obtain continuation + API key."""
    merged: dict[str, Any] = {
        "api_key": "",
        "client_version": DEFAULT_CLIENT_VERSION,
        "continuation": "",
        "start_epoch": None,
        "unavailable_reason": "",
    }
    for url in (
        f"https://www.youtube.com/watch?v={video_id}",
        f"https://www.youtube.com/live_chat?is_popout=1&v={video_id}",
    ):
        req = urllib.request.Request(url, headers=_default_headers())
        with opener.open(req, timeout=20) as resp:
            html = resp.read().decode("utf-8", errors="replace")
        info = parse_watch_bootstrap(html)
        for field in ("api_key", "client_version", "continuation", "start_epoch", "unavailable_reason"):
            if info.get(field) and not merged.get(field):
                merged[field] = info[field]
        if merged["api_key"] and merged["continuation"]:
            break
    return merged


def poll_once(
    opener: urllib.request.OpenerDirector,
    api_key: str,
    client_version: str,
    continuation: str,
) -> tuple[list[dict[str, Any]], str, float]:
    """Call Innertube get_live_chat once and return ``(actions, next_cont, delay_sec)``."""
    url = f"https://www.youtube.com/youtubei/v1/live_chat/get_live_chat?key={api_key}"
    payload = {
        "context": {
            "client": {
                "clientName": "WEB",
                "clientVersion": client_version,
                "hl": "en",
                "gl": "US",
            }
        },
        "continuation": continuation,
    }
    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode("utf-8"),
        headers=_default_headers({"Content-Type": "application/json"}),
        method="POST",
    )
    with opener.open(req, timeout=20) as resp:
        data = json.loads(resp.read().decode("utf-8", errors="replace"))
    lc = data.get("continuationContents", {}).get("liveChatContinuation", {})
    actions = lc.get("actions") or []
    next_cont, delay = extract_next_continuation(lc)
    return actions, next_cont, delay


def record_chat(
    video_id: str,
    output_path: str,
    cookies_path: str | None = None,
    max_seconds: int = 0,
    once: bool = False,
) -> int:
    """Continuously capture chat messages until stopped or stream chat ends."""
    opener = build_opener(cookies_path)
    seen_ids: set[str] = set()
    total_written = 0
    cursor_sec = 0.0
    start_epoch: float | None = None
    fallback_start = time.time()
    deadline = (fallback_start + max_seconds) if max_seconds > 0 else None

    os.makedirs(os.path.dirname(os.path.abspath(output_path)), exist_ok=True)

    api_key = ""
    client_version = DEFAULT_CLIENT_VERSION
    continuation = ""
    consecutive_errors = 0
    empty_cont_polls = 0

    with open(output_path, "a", encoding="utf-8") as fh:
        while not _STOP:
            if deadline is not None and time.time() >= deadline:
                break

            if not api_key or not continuation:
                try:
                    boot = fetch_bootstrap(opener, video_id)
                    api_key = boot["api_key"] or api_key
                    client_version = boot["client_version"] or client_version
                    continuation = boot["continuation"] or ""
                    if boot["start_epoch"] is not None:
                        start_epoch = boot["start_epoch"]
                    elif start_epoch is None:
                        start_epoch = fallback_start

                    if not continuation:
                        reason = boot.get("unavailable_reason") or "no_continuation"
                        print(f"[live_chat] bootstrap unavailable ({reason}), retrying...", file=sys.stderr)
                        consecutive_errors += 1
                        if once or (reason in ("private", "unavailable") and consecutive_errors >= 3):
                            break
                        time.sleep(min(30, 5 * consecutive_errors))
                        continue
                    consecutive_errors = 0
                except Exception as exc:
                    consecutive_errors += 1
                    print(f"[live_chat] bootstrap error ({consecutive_errors}): {exc}", file=sys.stderr)
                    if once:
                        break
                    time.sleep(min(30, 5 * consecutive_errors))
                    continue

            try:
                actions, next_cont, delay = poll_once(opener, api_key, client_version, continuation)
                consecutive_errors = 0
            except urllib.error.HTTPError as exc:
                consecutive_errors += 1
                print(f"[live_chat] HTTP {exc.code} on poll ({consecutive_errors})", file=sys.stderr)
                if exc.code in (400, 403, 404, 410):
                    continuation = ""
                if once:
                    break
                time.sleep(min(30, 3 * consecutive_errors))
                continue
            except Exception as exc:
                consecutive_errors += 1
                print(f"[live_chat] poll error ({consecutive_errors}): {exc}", file=sys.stderr)
                if once:
                    break
                time.sleep(min(20, 2 * consecutive_errors))
                continue

            batch_count = 0
            for action in actions:
                msg_id, row, cursor_sec, start_epoch = normalize_action(action, start_epoch, cursor_sec)
                if not row:
                    continue
                if msg_id:
                    if msg_id in seen_ids:
                        continue
                    seen_ids.add(msg_id)
                    if len(seen_ids) > 100_000:
                        seen_ids.clear()
                fh.write(json.dumps(row, ensure_ascii=False) + "\n")
                batch_count += 1
                total_written += 1

            if batch_count > 0:
                fh.flush()

            if once:
                break

            if next_cont:
                continuation = next_cont
                empty_cont_polls = 0
            else:
                empty_cont_polls += 1
                if empty_cont_polls >= 3:
                    continuation = ""
                    empty_cont_polls = 0
                else:
                    time.sleep(5)
                    continue

            sleep_until = time.time() + delay
            while not _STOP and time.time() < sleep_until:
                if deadline is not None and time.time() >= deadline:
                    break
                time.sleep(min(0.5, max(0.05, sleep_until - time.time())))

    print(f"[live_chat] finished ({total_written} messages written)", file=sys.stderr)
    return 0 if total_written > 0 else 2


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Capture YouTube live chat to compact JSONL.")
    parser.add_argument("video", help="YouTube watch URL or 11-char video ID")
    parser.add_argument("--output", "-o", required=True, help="Output JSONL file path")
    parser.add_argument("--cookies", help="Optional Netscape cookies.txt path")
    parser.add_argument("--max-seconds", type=int, default=0, help="Optional max runtime in seconds")
    parser.add_argument("--once", action="store_true", help="Poll a single batch and exit")
    args = parser.parse_args(argv)

    video_id = extract_video_id(args.video)
    if not video_id:
        print(f"[live_chat] invalid video url/id: {args.video}", file=sys.stderr)
        return 2

    signal.signal(signal.SIGINT, _handle_signal)
    signal.signal(signal.SIGTERM, _handle_signal)
    return record_chat(
        video_id=video_id,
        output_path=args.output,
        cookies_path=args.cookies,
        max_seconds=args.max_seconds,
        once=args.once,
    )


if __name__ == "__main__":
    sys.exit(main())
