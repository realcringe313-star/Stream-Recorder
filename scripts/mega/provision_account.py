#!/usr/bin/env python3
"""Provision a single fresh free MEGA.nz (20 GB) account via Mail.tm + megatools.

Security:
  - Never prints passwords to stdout or stderr (safe for public CI logs).
  - Writes credentials only to the --out JSON file with mode 0600.
  - Uses Python stdlib only (no faker/pymailtm/requests required).
"""

import argparse
import html
import json
import os
import random
import re
import secrets
import shutil
import string
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

MAIL_TM_API = "https://api.mail.tm"


def _api(url: str, method: str = "GET", body: dict | None = None, token: str | None = None) -> dict:
    headers = {"User-Agent": "Mozilla/5.0", "Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.loads(resp.read().decode("utf-8"))


def provision_account(megatools_bin: str, timeout_sec: int = 120) -> dict:
    domains_data = _api(f"{MAIL_TM_API}/domains")
    domains = domains_data.get("hydra:member") or []
    if not domains:
        raise RuntimeError("mail.tm returned no available domains")
    domain = domains[0]["domain"]

    local = "tml" + "".join(random.choices(string.ascii_lowercase + string.digits, k=10))
    email = f"{local}@{domain}"
    mail_pass = secrets.token_urlsafe(14)

    _api(f"{MAIL_TM_API}/accounts", "POST", {"address": email, "password": mail_pass})
    token = _api(f"{MAIL_TM_API}/token", "POST", {"address": email, "password": mail_pass})["token"]

    mega_pass = "Tml!" + "".join(random.choices(string.ascii_letters + string.digits, k=16)) + "#9"
    reg = subprocess.run(
        [
            megatools_bin,
            "reg",
            "--scripted",
            "--register",
            "--email",
            email,
            "--name",
            "TML Archive",
            "--password",
            mega_pass,
        ],
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
    )
    if reg.returncode != 0:
        raise RuntimeError(f"megatools reg failed (rc={reg.returncode})")

    verify_tmpl = reg.stdout.strip()
    mega_link = None
    deadline = time.time() + timeout_sec
    while time.time() < deadline:
        msgs = _api(f"{MAIL_TM_API}/messages", token=token).get("hydra:member") or []
        if msgs:
            mid = msgs[0]["id"]
            full = _api(f"{MAIL_TM_API}/messages/{mid}", token=token)
            raw_html = full.get("html") or []
            if isinstance(raw_html, str):
                raw_html = [raw_html]
            body = (full.get("text") or "") + "\n" + " ".join(raw_html)
            body = html.unescape(body)
            m = re.search(r"https?://mega\.nz/#confirm[^\s\"'<>]+", body)
            if not m:
                m = re.search(r"https?://[^\s\"'<>]*mega\.nz[^\s\"'<>]+", body)
            if m:
                mega_link = m.group(0)
                break
        time.sleep(5)

    if not mega_link:
        raise RuntimeError(f"No MEGA verification email arrived within {timeout_sec}s")

    cmd_str = verify_tmpl.replace("@LINK@", mega_link)
    m_args = re.search(r"--verify\s+(\S+)\s+(\S+)", cmd_str)
    if not m_args:
        raise RuntimeError("Unexpected megatools --verify template")

    ver = subprocess.run(
        [megatools_bin, "reg", "--scripted", "--verify", m_args.group(1), m_args.group(2)],
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
    )
    if ver.returncode != 0:
        raise RuntimeError(f"megatools verify failed (rc={ver.returncode})")

    return {"email": email, "password": mega_pass, "provider": "mail.tm"}


def main() -> int:
    parser = argparse.ArgumentParser(description="Create and verify one fresh MEGA.nz account.")
    parser.add_argument("--out", required=True, help="Output JSON file (written with chmod 0600)")
    parser.add_argument("--timeout", type=int, default=120, help="Seconds to wait for verification email")
    args = parser.parse_args()

    megatools_bin = shutil.which("megatools")
    if not megatools_bin:
        print("ERROR: megatools binary not found in PATH", file=sys.stderr)
        return 1

    try:
        creds = provision_account(megatools_bin, timeout_sec=args.timeout)
    except Exception as exc:
        print(f"ERROR: auto-provision failed: {exc}", file=sys.stderr)
        return 1

    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(creds), encoding="utf-8")
    os.chmod(out_path, 0o600)
    print(f"Provisioned fresh MEGA account: {creds['email']} (credentials saved privately to {out_path})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
