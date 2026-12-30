#!/usr/bin/env python3
"""Publish compact live-chat JSON files to Catbox and record links in the index."""
from __future__ import annotations

import json
import os
import pathlib
import subprocess
import sys

DEFAULT_ROOT = pathlib.Path(__file__).resolve().parents[2]
ROOT = pathlib.Path(os.environ.get("REPO_ROOT", str(DEFAULT_ROOT))).resolve()
CHAT_DIR = ROOT / "data" / "chat"
RECORDINGS = ROOT / "data" / "recordings.json"
UPLOADER = ROOT / "scripts" / "catbox" / "upload_to_catbox.sh"


def log(message: str) -> None:
    print(f"ChatCatbox: {message}", flush=True)


def valid_chat(path: pathlib.Path) -> int:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return 0
    if not isinstance(data, dict):
        return 0
    if data.get("demo") is True or not isinstance(data.get("messages"), list):
        return 0
    return len(data["messages"])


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
        if rec is not None and not str(rec.get("chat_url", "")).strip():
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
        if existing.startswith("https://files.catbox.moe/"):
            skipped += 1
            continue
        url = upload(path)
        if not url:
            failed += 1
            continue
        uploaded += 1
        if rec is not None:
            rec["chat_url"] = url
            rec["catbox_chat"] = url
        log(f"{vid}: {count} messages -> Catbox")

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
