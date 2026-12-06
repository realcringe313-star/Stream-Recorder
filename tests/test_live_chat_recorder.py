#!/usr/bin/env python3
"""Unit tests for scripts/live_chat_recorder.py (offline, no network)."""

import json
import os
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "scripts"))
import live_chat_recorder as lcr  # noqa: E402


class TestLiveChatRecorder(unittest.TestCase):
    def test_extract_video_id(self):
        self.assertEqual(lcr.extract_video_id("https://www.youtube.com/watch?v=2LaaLcPd_kc"), "2LaaLcPd_kc")
        self.assertEqual(lcr.extract_video_id("https://youtu.be/2LaaLcPd_kc?t=10"), "2LaaLcPd_kc")
        self.assertEqual(lcr.extract_video_id("2LaaLcPd_kc"), "2LaaLcPd_kc")
        self.assertEqual(lcr.extract_video_id("bad"), "")

    def test_parse_watch_bootstrap_live_chat_and_private(self):
        html = (
            '{"INNERTUBE_API_KEY":"AIzaTestKey123","clientVersion":"2.20261203.03.00",'
            '"startTimestamp":"2026-12-06T10:00:00+00:00",'
            '"liveChatRenderer":{"continuations":[{"reloadContinuationData":'
            '{"continuation":"0ofMyAOEARpeTestToken1234567890"}}]}}'
        )
        boot = lcr.parse_watch_bootstrap(html)
        self.assertEqual(boot["api_key"], "AIzaTestKey123")
        self.assertEqual(boot["client_version"], "2.20261203.03.00")
        self.assertEqual(boot["continuation"], "0ofMyAOEARpeTestToken1234567890")
        self.assertIsNotNone(boot["start_epoch"])
        self.assertEqual(boot["unavailable_reason"], "")

        priv = lcr.parse_watch_bootstrap("<div>This video is private</div>")
        self.assertEqual(priv["unavailable_reason"], "private")

    def test_normalize_action_variants(self):
        start_epoch = 1796551200.0  # 2026-12-06T10:00:00Z approx baseline

        # Text message with timestampUsec + emoji run
        text_action = {
            "addChatItemAction": {
                "item": {
                    "liveChatTextMessageRenderer": {
                        "id": "msg-1",
                        "authorName": {"simpleText": " @Alice "},
                        "message": {
                            "runs": [
                                {"text": "Salam "},
                                {"emoji": {"shortcuts": [":smile:"]}},
                            ]
                        },
                        "timestampUsec": str(int((start_epoch + 12.5) * 1_000_000)),
                    }
                }
            }
        }
        mid, row, cur, _ = lcr.normalize_action(text_action, start_epoch, 0.0)
        self.assertEqual(mid, "msg-1")
        self.assertEqual(row, {"t": 12.5, "a": "@Alice", "m": "Salam :smile:"})
        self.assertEqual(cur, 12.5)

        # Super Chat
        paid_action = {
            "addChatItemAction": {
                "item": {
                    "liveChatPaidMessageRenderer": {
                        "id": "msg-2",
                        "authorName": {"simpleText": "Bob"},
                        "purchaseAmountText": {"simpleText": "$5.00"},
                        "message": {"runs": [{"text": "Keep going"}]},
                        "timestampUsec": str(int((start_epoch + 20.0) * 1_000_000)),
                    }
                }
            }
        }
        mid, row, cur, _ = lcr.normalize_action(paid_action, start_epoch, cur)
        self.assertEqual(mid, "msg-2")
        self.assertEqual(row, {"t": 20.0, "a": "Bob", "m": "Keep going", "p": "$5.00", "k": "super"})

        # Membership without explicit offset uses monotonic cursor
        mem_action = {
            "addChatItemAction": {
                "item": {
                    "liveChatMembershipItemRenderer": {
                        "id": "msg-3",
                        "authorName": {"simpleText": "Cara"},
                    }
                }
            }
        }
        mid, row, cur, _ = lcr.normalize_action(mem_action, start_epoch, cur)
        self.assertEqual(mid, "msg-3")
        self.assertEqual(row, {"t": 20.0, "a": "Cara", "m": "joined the members", "k": "member"})

    def test_convert_chat_accepts_live_jsonl(self):
        convert = os.path.join(os.path.dirname(__file__), "..", "scripts", "convert-chat.mjs")
        try:
            node_chk = subprocess.run(["node", "--version"], capture_output=True)
        except FileNotFoundError:
            self.skipTest("node not installed")
        if node_chk.returncode != 0:
            self.skipTest("node not installed")

        with tempfile.TemporaryDirectory() as tmp:
            src = os.path.join(tmp, "chat.raw.jsonl")
            dst = os.path.join(tmp, "chat.json")
            rows = [
                {"t": 5.2, "a": "Alice", "m": "first"},
                {"t": 2.0, "a": "Bob", "m": "earlier", "p": "$2.00", "k": "super"},
            ]
            with open(src, "w", encoding="utf-8") as fh:
                for r in rows:
                    fh.write(json.dumps(r) + "\n")
            res = subprocess.run(["node", convert, src, dst], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr)
            with open(dst, encoding="utf-8") as fh:
                out = json.load(fh)
            self.assertEqual(len(out["messages"]), 2)
            self.assertEqual(out["messages"][0]["a"], "Bob")
            self.assertEqual(out["messages"][0]["k"], "super")
            self.assertEqual(out["messages"][1]["a"], "Alice")


if __name__ == "__main__":
    unittest.main()
