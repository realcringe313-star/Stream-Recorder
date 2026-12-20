#!/usr/bin/env python3
"""Generate a temporary rclone.conf pooling multiple MEGA accounts into one union remote.

Sources (in priority order):
  1. MEGA_ACCOUNTS_JSON env var: JSON array [{"email":"...","password":"..."}]
     or object {"accounts":[...]}.
  2. CSV file passed via --csv (default: scripts/mega/accounts.csv).

Never prints emails' passwords or writes plaintext passwords into rclone.conf
(uses `rclone obscure` when available, or --obscure-cmd for offline tests).
"""

import argparse
import csv
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
DEFAULT_CSV = SCRIPT_DIR / "accounts.csv"


def load_accounts(csv_path: Path, max_accounts: int = 0) -> list[tuple[str, str]]:
    raw = os.environ.get("MEGA_ACCOUNTS_JSON", "").strip()
    accounts: list[tuple[str, str]] = []

    if raw:
        data = json.loads(raw)
        items = data.get("accounts", data) if isinstance(data, dict) else data
        if not isinstance(items, list):
            raise ValueError("MEGA_ACCOUNTS_JSON must be a JSON array or {accounts: [...]}")
        for item in items:
            if not isinstance(item, dict):
                continue
            email = str(item.get("email") or item.get("Email") or "").strip()
            pwd = str(
                item.get("password")
                or item.get("mega_password")
                or item.get("MEGA Password")
                or ""
            ).strip()
            if email and pwd:
                accounts.append((email, pwd))
    elif csv_path.is_file():
        with csv_path.open("r", encoding="utf-8", newline="") as fh:
            reader = csv.reader(fh)
            next(reader, None)  # skip header
            for row in reader:
                if len(row) < 2:
                    continue
                email = row[0].strip().strip('"')
                pwd = row[1].strip().strip('"')
                if email and pwd and "@" in email:
                    accounts.append((email, pwd))

    # Deduplicate by lowercase email while preserving order
    seen: set[str] = set()
    unique: list[tuple[str, str]] = []
    for email, pwd in accounts:
        key = email.lower()
        if key in seen:
            continue
        seen.add(key)
        unique.append((email, pwd))

    if max_accounts > 0:
        unique = unique[:max_accounts]
    return unique


def obscure_password(password: str, rclone_bin: str) -> str:
    proc = subprocess.run(
        [rclone_bin, "obscure", password],
        capture_output=True,
        text=True,
        timeout=15,
        check=False,
    )
    if proc.returncode != 0 or not proc.stdout.strip():
        raise RuntimeError(f"rclone obscure failed (rc={proc.returncode})")
    return proc.stdout.strip()


def build_config(
    accounts: list[tuple[str, str]],
    folder: str,
    union_name: str,
    rclone_bin: str,
) -> str:
    folder = folder.strip("/")
    lines: list[str] = []
    upstreams: list[str] = []

    for idx, (email, pwd) in enumerate(accounts, start=1):
        remote = f"mega{idx}"
        obs = obscure_password(pwd, rclone_bin)
        lines.extend(
            [
                f"[{remote}]",
                "type = mega",
                f"user = {email}",
                f"pass = {obs}",
                "",
            ]
        )
        upstreams.append(f"{remote}:{folder}" if folder else f"{remote}:")

    lines.extend(
        [
            f"[{union_name}]",
            "type = union",
            f"upstreams = {' '.join(upstreams)}",
            "action_policy = epall",
            "create_policy = ff",
            "search_policy = ff",
            "",
        ]
    )
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate rclone.conf for a multi-account MEGA pool.")
    parser.add_argument("--out", required=True, help="Destination path for rclone.conf")
    parser.add_argument("--csv", default=str(DEFAULT_CSV), help="Fallback CSV file with MEGA accounts")
    parser.add_argument("--folder", default="The_Muslim_Lantern_Collection", help="Remote folder name on each account")
    parser.add_argument("--union-name", default="mega_pool", help="Name of the unified rclone union remote")
    parser.add_argument("--max-accounts", type=int, default=0, help="Limit number of accounts (0 = all)")
    args = parser.parse_args()

    rclone_bin = shutil.which("rclone")
    if not rclone_bin:
        print("ERROR: rclone binary not found in PATH", file=sys.stderr)
        return 1

    try:
        accounts = load_accounts(Path(args.csv), max_accounts=args.max_accounts)
    except Exception as exc:
        print(f"ERROR: failed to load MEGA accounts: {exc}", file=sys.stderr)
        return 1

    if not accounts:
        print("ERROR: no MEGA accounts found (set MEGA_ACCOUNTS_JSON or provide accounts.csv)", file=sys.stderr)
        return 1

    try:
        cfg_text = build_config(accounts, args.folder, args.union_name, rclone_bin)
    except Exception as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1

    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(cfg_text, encoding="utf-8")
    os.chmod(out_path, 0o600)

    print(f"Generated {len(accounts)} MEGA remote(s) + union [{args.union_name}] -> {out_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
