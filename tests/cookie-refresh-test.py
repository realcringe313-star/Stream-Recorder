#!/usr/bin/env python3
"""Offline tests for scripts/refresh-youtube-cookies.py (dummy cookies only)."""
import base64
import importlib.util
import os
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location(
    "refresh", os.path.join(ROOT, "scripts", "refresh-youtube-cookies.py"))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

NOW = int(time.time())
DAY = 86400


def jar_text(sid_expiry, extra=True):
    lines = ["# Netscape HTTP Cookie File"]
    for name in ("SID", "SSID", "HSID", "APISID", "SAPISID",
                 "__Secure-1PSID", "__Secure-3PSID"):
        lines.append(f".youtube.com\tTRUE\t/\tTRUE\t{sid_expiry}\t{name}\tdummy-{name}")
    if extra:
        lines.append(f".youtube.com\tTRUE\t/\tTRUE\t{sid_expiry + 400 * DAY}\tPREF\tdummy")
    return "\n".join(lines) + "\n"


failures = 0


def check(label, cond):
    global failures
    print(("  ✅ " if cond else "  ❌ ") + label)
    if not cond:
        failures += 1


before = jar_text(NOW + 30 * DAY)

check("plain secret decodes unchanged",
      mod.decode_secret(before).strip() == before.strip())
check("base64 secret decodes",
      mod.decode_secret(base64.b64encode(before.encode()).decode()).strip()
      == before.strip())

ok, _ = mod.validate(before, jar_text(NOW + 60 * DAY), now=NOW)
check("extended expiry validates", ok)

ok, reason = mod.validate(before, jar_text(NOW + 10 * DAY), now=NOW)
check("expiry moving backwards is rejected", not ok)

missing = before.replace("SID\tdummy-SID", "SIDX\tdummy")
ok, _ = mod.validate(before, missing, now=NOW)
check("losing a critical cookie is rejected", not ok)

ok, _ = mod.validate(before, jar_text(NOW - DAY), now=NOW)
check("expired refreshed jar is rejected", not ok)

check("identical jars have identical fingerprints",
      mod.fingerprint(before) == mod.fingerprint(before))
check("rotated jar has a different fingerprint",
      mod.fingerprint(before) != mod.fingerprint(jar_text(NOW + 60 * DAY)))

roundtrip = mod.jar_to_text(mod.load_jar(before))
ok, _ = mod.validate(before, roundtrip, now=NOW)
check("jar round-trips through Netscape format", ok)

print()
if failures:
    print(f"RESULT: RED — {failures} assertion(s) failed")
    sys.exit(1)
print("RESULT: GREEN — cookie self-refresh validation guards hold")
