#!/usr/bin/env python3
"""Chat completeness, merge and chat_url verification (audit H9).

A partial chat used to count as complete merely for holding >0 messages:
it blocked recapture forever, and a smaller capture could overwrite a
fuller one. This module is the one place that decides completeness:

  * count    — against an expected count when one is known (a fuller
               capture seen before); never accept fewer.
  * span     — first/last message offsets against the expected stream
               duration (recordings.json duration_sec, or the recorder's
               capture elapsed time). A chat ending well before the
               stream ended, or starting well into it, is incomplete.
               Chat running LONGER than the indexed duration is fine
               (duration_sec is sometimes a part, chat span is truth).
  * neither known — completeness is "unknown", not "complete": callers
               recapture and merge rather than trusting >0.

Merging is a multiplicity-preserving union (chat rows have no ids, and
identical rows can legitimately repeat): for each distinct row keep the
largest multiplicity seen in any input, so a merge never shrinks below
any input. Writes are read-merge-write and atomic.

CLI (exit 0 complete/ok, 5 incomplete, 2 empty/invalid/unverified):
  chat_quality.py stats FILE [--expected-duration S] [--expected-count N]
  chat_quality.py merge OUT IN [IN...]      (OUT may also be an input)
  chat_quality.py verify-url URL [--expected-duration S]
                                 [--expected-count N] [--min-count N]
"""
from __future__ import annotations

import argparse
import collections
import json
import os
import pathlib
import sys
import urllib.request

# Tolerances: real complete chats end within ~40s of duration_sec and
# start within ~60s. Allow a quiet tail / slow start, not a missing chunk.
END_TOL_MIN = 300.0
END_TOL_FRAC = 0.05
START_TOL_MIN = 600.0
START_TOL_FRAC = 0.10


def load_messages(data) -> list[dict] | None:
    """Compact replay dict -> validated message list, else None."""
    if not isinstance(data, dict) or data.get("demo") is True:
        return None
    msgs = data.get("messages")
    if not isinstance(msgs, list):
        return None
    out = []
    for m in msgs:
        if not isinstance(m, dict):
            return None
        t, a, text = m.get("t"), m.get("a"), m.get("m")
        if not isinstance(t, (int, float)) or isinstance(t, bool) or t < 0:
            return None
        if not isinstance(a, str) or not isinstance(text, str) or not text:
            return None
        row = {"t": float(t), "a": a, "m": text}
        if m.get("k") == "super":
            row["p"] = str(m.get("p") or "")
            row["k"] = "super"
        elif m.get("k") == "member":
            row["k"] = "member"
        out.append(row)
    out.sort(key=lambda r: r["t"])
    return out


def read_chat(path) -> list[dict] | None:
    try:
        return load_messages(json.loads(pathlib.Path(path).read_text(encoding="utf-8")))
    except Exception:
        return None


def stats(messages: list[dict], expected_duration: float = 0,
          expected_count: int = 0) -> dict:
    count = len(messages)
    first = messages[0]["t"] if count else None
    last = messages[-1]["t"] if count else None
    reasons: list[str] = []
    if count == 0:
        reasons.append("empty")
    if expected_count and count < expected_count:
        reasons.append(f"count {count} < expected {expected_count}")
    if expected_duration and count:
        end_tol = max(END_TOL_MIN, END_TOL_FRAC * expected_duration)
        start_tol = max(START_TOL_MIN, START_TOL_FRAC * expected_duration)
        if last < expected_duration - end_tol:
            reasons.append(
                f"ends {last:.0f}s, expected ~{expected_duration:.0f}s")
        if first > start_tol:
            reasons.append(f"starts {first:.0f}s into stream")
    known = bool(expected_count or expected_duration)
    return {
        "count": count,
        "first": first,
        "last": last,
        "span": (last - first) if count else 0,
        "expected_duration": expected_duration or 0,
        "expected_count": expected_count or 0,
        # complete only when an expectation exists and nothing failed it
        "complete": bool(count and known and not reasons),
        "known": known,
        "reasons": reasons,
    }


def row_key(m: dict):
    return (m["t"], m["a"], m["m"], m.get("p", ""), m.get("k", ""))


def merge_messages(*lists: list[dict]) -> list[dict]:
    """Multiplicity-preserving union: never smaller than any input."""
    best: dict = {}
    for msgs in lists:
        for key, n in collections.Counter(row_key(m) for m in msgs).items():
            if n > best.get(key, (0, None))[0]:
                best[key] = (n, key)
    out = []
    for key, (n, _) in best.items():
        t, a, text, p, k = key
        row = {"t": t, "a": a, "m": text}
        if k == "super":
            row["p"] = p
            row["k"] = "super"
        elif k == "member":
            row["k"] = "member"
        out.extend(dict(row) for _ in range(n))
    out.sort(key=lambda r: r["t"])
    return out


def write_chat(path, messages: list[dict]) -> None:
    path = pathlib.Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps({"messages": messages}, ensure_ascii=False),
                   encoding="utf-8")
    tmp.replace(path)


def verify_url(url: str, expected_duration: float = 0,
               expected_count: int = 0, min_count: int = 1,
               timeout: float | None = None) -> dict:
    """HTTP 200 + parse + count/span check. Never trust a bare link."""
    if timeout is None:
        timeout = float(os.environ.get("CHAT_VERIFY_TIMEOUT", "30"))
    result = {"url": url, "ok": False, "status": None, "count": 0,
              "complete": False, "known": False, "reasons": []}
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "stream-recorder-chat-verify"})
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            result["status"] = resp.status
            if resp.status != 200:
                result["reasons"].append(f"HTTP {resp.status}")
                return result
            body = resp.read(64 * 1024 * 1024)
    except Exception as exc:  # DNS, TLS, 404, timeout — all unverified
        result["reasons"].append(f"fetch failed: {exc.__class__.__name__}")
        return result
    try:
        messages = load_messages(json.loads(body.decode("utf-8")))
    except Exception:
        messages = None
    if messages is None:
        result["reasons"].append("unparseable chat JSON")
        return result
    s = stats(messages, expected_duration, expected_count)
    result.update({k: s[k] for k in ("count", "first", "last", "span",
                                     "complete", "known", "reasons")})
    if s["count"] < max(1, min_count):
        result["reasons"].append(f"count {s['count']} < min {min_count}")
        return result
    result["ok"] = True
    return result


def _exit_for(s: dict) -> int:
    if s["count"] == 0:
        return 2
    return 0 if s["complete"] else 5


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("stats", "verify-url"):
        p = sub.add_parser(name)
        p.add_argument("target")
        p.add_argument("--expected-duration", type=float, default=0)
        p.add_argument("--expected-count", type=int, default=0)
        if name == "verify-url":
            p.add_argument("--min-count", type=int, default=1)
    p = sub.add_parser("merge")
    p.add_argument("out")
    p.add_argument("inputs", nargs="+")
    args = ap.parse_args(argv)

    if args.cmd == "stats":
        messages = read_chat(args.target)
        if messages is None:
            print(json.dumps({"count": 0, "complete": False, "known": False,
                              "reasons": ["unparseable"]}))
            return 2
        s = stats(messages, args.expected_duration, args.expected_count)
        print(json.dumps(s))
        return _exit_for(s)

    if args.cmd == "verify-url":
        r = verify_url(args.target, args.expected_duration,
                       args.expected_count, args.min_count)
        print(json.dumps(r))
        if not r["ok"]:
            return 2
        return 0 if r["complete"] else 5

    # merge: read every input first (OUT may be one of them), then write.
    lists = []
    for path in args.inputs:
        messages = read_chat(path)
        if messages:
            lists.append(messages)
    merged = merge_messages(*lists)
    if not merged:
        print(json.dumps({"count": 0, "reasons": ["no valid input"]}))
        return 2
    write_chat(args.out, merged)
    print(json.dumps(stats(merged)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
