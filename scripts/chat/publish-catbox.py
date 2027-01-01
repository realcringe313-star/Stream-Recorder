#!/usr/bin/env python3
"""Publish compact live-chat JSON files to Catbox and record links in the index."""
from __future__ import annotations

import json
import os
import pathlib
import subprocess
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import chat_quality

DEFAULT_ROOT = pathlib.Path(__file__).resolve().parents[2]
ROOT = pathlib.Path(os.environ.get("REPO_ROOT", str(DEFAULT_ROOT))).resolve()
CHAT_DIR = ROOT / "data" / "chat"
RECORDINGS = ROOT / "data" / "recordings.json"
UPLOADER = ROOT / "scripts" / "catbox" / "upload_to_catbox.sh"


def log(message: str) -> None:
    print(f"ChatCatbox: {message}", flush=True)


def valid_chat(path: pathlib.Path) -> int:
    messages = chat_quality.read_chat(path)
    return len(messages) if messages else 0


def chat_stats(path: pathlib.Path, rec: dict | None) -> dict:
    messages = chat_quality.read_chat(path) or []
    return chat_quality.stats(
        messages,
        expected_duration=float((rec or {}).get("duration_sec") or 0),
        expected_count=int((rec or {}).get("chat_messages") or 0),
    )


def verify_link(url: str, min_count: int) -> dict:
    """chat_url is only trusted after 200 + parse + count (H9)."""
    if os.environ.get("CATBOX_TEST_URL"):
        return {"ok": True, "count": min_count, "complete": True}
    retries = max(1, int(os.environ.get("CHAT_VERIFY_RETRIES", "3")))
    result = {"ok": False, "count": 0}
    for attempt in range(retries):
        result = chat_quality.verify_url(url, min_count=min_count)
        if result["ok"]:
            return result
        if attempt + 1 < retries:
            time.sleep(float(os.environ.get("CHAT_VERIFY_SLEEP", "5")))
    return result


def repo_chat_url(vid: str) -> str:
    repo = os.environ.get("GITHUB_REPOSITORY", "realcringe313-star/Stream-Recorder")
    return f"https://raw.githubusercontent.com/{repo}/main/data/chat/{vid}.json"


def ensure_chat_urls(records: list[dict], by_id: dict) -> int:
    """Every archived chat gets a chat_url, Catbox or not.

    A valid data/chat/<id>.json committed in the repo IS archived, so a
    recording whose chat_url is still empty points at that repo copy.
    Existing non-empty links (Archive.org / Catbox) are never overwritten.
    """
    changed = 0
    for path in sorted(CHAT_DIR.glob("*.json")):
        vid = path.stem
        if len(vid) != 11 or valid_chat(path) <= 0:
            continue
        rec = by_id.get(vid)
        if rec is None:
            continue
        st = chat_stats(path, rec)
        # Expected count/span for future completeness checks; the recorded
        # count only ever grows, so a smaller capture cannot lower the bar.
        if st["count"] > int(rec.get("chat_messages") or 0):
            rec["chat_messages"] = st["count"]
            changed += 1
        span = round(st["span"])
        if span != int(rec.get("chat_span_sec") or 0):
            rec["chat_span_sec"] = span
            changed += 1
        if bool(rec.get("chat_complete")) != st["complete"]:
            rec["chat_complete"] = st["complete"]
            changed += 1
        existing = str(rec.get("chat_url", "")).strip()
        if not existing:
            rec["chat_url"] = repo_chat_url(vid)
            changed += 1
        elif existing != repo_chat_url(vid):
            # Keep an Archive/Catbox link only if it verifies AND holds at
            # least as many messages as the repo copy; a dead or smaller
            # link is replaced by the repo copy, never the reverse (H9).
            verified = verify_link(existing, min_count=1)
            if not verified["ok"] or verified["count"] < st["count"]:
                log(f"{vid}: chat_url unverified/smaller "
                    f"({verified['count']} vs repo {st['count']}), "
                    "pointing at repo copy")
                rec["chat_url"] = repo_chat_url(vid)
                changed += 1
    if changed and records:
        tmp = RECORDINGS.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(records, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        tmp.replace(RECORDINGS)
        log(f"chat_url backfilled from repo copy for {changed} recording(s)")
    return changed


def upload(path: pathlib.Path) -> str | None:
    env = os.environ.copy()
    result = subprocess.run(
        ["bash", str(UPLOADER), str(path)],
        capture_output=True,
        text=True,
        timeout=360,
        env=env,
    )
    url = (result.stdout or "").strip().splitlines()[-1] if result.stdout else ""
    if result.returncode == 0 and url.startswith("https://files.catbox.moe/"):
        return url
    if result.stderr:
        log((result.stderr or "").strip()[:240])
    return None


def main() -> int:
    if not CHAT_DIR.exists():
        log("no chat directory")
        return 0

    records: list[dict] = []
    if RECORDINGS.exists():
        try:
            loaded = json.loads(RECORDINGS.read_text(encoding="utf-8"))
            if isinstance(loaded, list):
                records = loaded
        except Exception as exc:
            log(f"refusing to update recordings.json: {exc}")

    by_id = {str(r.get("video_id", "")): r for r in records if r.get("video_id")}

    # Catbox rejects anonymous uploads from GitHub Actions with
    # "HTTP 412: Invalid uploader". The chat JSON committed under data/chat/
    # is the authoritative archive, so a missing userhash must not fail the
    # whole archiver every run and mask real capture failures. Publishing
    # resumes automatically once the CATBOX_USERHASH secret is set.
    if not os.environ.get("CATBOX_USERHASH") and not os.environ.get("CATBOX_TEST_URL"):
        # No Catbox mirror, but the repo copy is archived: chat_url must
        # still be set, or the index claims no chat forever (2026-12-30).
        ensure_chat_urls(records, by_id)
        pending = 0
        for path in sorted(CHAT_DIR.glob("*.json")):
            if len(path.stem) != 11 or valid_chat(path) <= 0:
                continue
            existing = str((by_id.get(path.stem) or {}).get("chat_url", ""))
            if not existing.startswith("https://files.catbox.moe/"):
                pending += 1
        log(
            "CATBOX_USERHASH not set; skipping Catbox mirror for "
            f"{pending} chat(s). Repo copies under data/chat/ remain archived."
        )
        print(f"uploaded=0 skipped={pending} failed=0")
        out = os.environ.get("GITHUB_OUTPUT")
        if out:
            with open(out, "a", encoding="utf-8") as fh:
                fh.write(f"uploaded=0\nskipped={pending}\nfailed=0\n")
        return 0

    uploaded = 0
    skipped = 0
    failed = 0

    for path in sorted(CHAT_DIR.glob("*.json")):
        vid = path.stem
        if len(vid) != 11:
            continue
        count = valid_chat(path)
        if count <= 0:
            continue
        rec = by_id.get(vid)
        existing = str((rec or {}).get("chat_url", ""))
        if existing and not existing.startswith("https://files.catbox.moe/"):
            # A fuller verified Archive copy outranks uploading the
            # (possibly partial) repo copy over its link.
            verified = verify_link(existing, min_count=1)
            if verified["ok"] and verified["count"] > count:
                log(f"{vid}: existing chat_url fuller "
                    f"({verified['count']} > repo {count}), keeping it")
                skipped += 1
                continue
        if existing.startswith("https://files.catbox.moe/"):
            # Skip only a verified Catbox copy holding the full chat; a
            # dead/smaller one is re-uploaded and replaced (H9).
            if verify_link(existing, min_count=count)["ok"]:
                skipped += 1
                continue
            log(f"{vid}: existing Catbox chat unverified/smaller, re-uploading")
        url = upload(path)
        if not url or not verify_link(url, min_count=count)["ok"]:
            failed += 1
            log(f"{vid}: Catbox upload unverified, keeping repo copy link")
            continue
        uploaded += 1
        if rec is not None:
            rec["chat_url"] = url
            rec["catbox_chat"] = url
        log(f"{vid}: {count} messages -> Catbox (verified)")

    if uploaded and records:
        tmp = RECORDINGS.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(records, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        tmp.replace(RECORDINGS)

    # Catbox upload failed for some chats: they are still archived in the
    # repo, so fill any chat_url left empty with the repo copy.
    ensure_chat_urls(records, by_id)

    summary = f"uploaded={uploaded} skipped={skipped} failed={failed}"
    print(summary)
    out = os.environ.get("GITHUB_OUTPUT")
    if out:
        with open(out, "a", encoding="utf-8") as fh:
            fh.write(f"uploaded={uploaded}\nskipped={skipped}\nfailed={failed}\n")
    return 1 if failed and not uploaded and not skipped else 0


if __name__ == "__main__":
    sys.exit(main())
