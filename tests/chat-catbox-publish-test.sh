#!/usr/bin/env bash
# Chat Catbox publishing: only valid compact chat files are uploaded, the
# Catbox URL becomes chat_url, and a second run skips the duplicate upload.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PYTHON_BIN="${PYTHON_BIN:-python3}"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/data/chat" "$TMP/scripts/catbox"
cp "$ROOT/scripts/catbox/upload_to_catbox.sh" "$TMP/scripts/catbox/"

VID=abcdefghijk
printf '%s' '{"messages":[{"t":1,"a":"Alice","m":"hello"}]}' > "$TMP/data/chat/$VID.json"
printf '%s' '{"messages":[]}' > "$TMP/data/chat/emptyvid001.json"
printf '%s' '[{"video_id":"abcdefghijk","chat_url":""}]' > "$TMP/data/recordings.json"

REPO_ROOT="$TMP" CATBOX_TEST_URL="https://files.catbox.moe/testchat.json" \
  "$PYTHON_BIN" "$ROOT/scripts/chat/publish-catbox.py" > "$TMP/first.log"
grep -q 'uploaded=1' "$TMP/first.log" || { echo 'RED: valid chat was not uploaded'; exit 1; }
grep -q 'https://files.catbox.moe/testchat.json' "$TMP/data/recordings.json" \
  || { echo 'RED: Catbox chat URL missing from recordings.json'; exit 1; }
if grep -q 'emptyvid001' "$TMP/data/recordings.json"; then
  echo 'RED: empty chat was published'; exit 1
fi

REPO_ROOT="$TMP" CATBOX_TEST_URL="https://files.catbox.moe/testchat.json" \
  "$PYTHON_BIN" "$ROOT/scripts/chat/publish-catbox.py" > "$TMP/second.log"
grep -q 'uploaded=0' "$TMP/second.log" && grep -q 'skipped=1' "$TMP/second.log" \
  || { echo 'RED: duplicate Catbox upload was not skipped'; exit 1; }

# Without a userhash Catbox rejects anonymous Actions uploads (HTTP 412).
# The repo copy is the archive, so publishing must skip cleanly, not fail.
printf '%s' '[{"video_id":"abcdefghijk","chat_url":""}]' > "$TMP/data/recordings.json"
if ! REPO_ROOT="$TMP" CATBOX_USERHASH="" CATBOX_TEST_URL="" \
  "$PYTHON_BIN" "$ROOT/scripts/chat/publish-catbox.py" > "$TMP/nouserhash.log"; then
  echo 'RED: missing CATBOX_USERHASH failed the publisher'; exit 1
fi
grep -q 'uploaded=0 skipped=1 failed=0' "$TMP/nouserhash.log" \
  || { echo 'RED: missing CATBOX_USERHASH was not skipped cleanly'; exit 1; }
# Archived in the repo = chat_url set, even with no Catbox mirror
# (2026-12-30: chat_url stayed empty for every archiver-captured chat).
grep -q 'https://raw.githubusercontent.com/realcringe313-star/Stream-Recorder/main/data/chat/abcdefghijk.json' \
  "$TMP/data/recordings.json" \
  || { echo 'RED: repo-archived chat got no chat_url without Catbox'; exit 1; }

# An existing chat_url is preserved only when it verifies (200+parse+count,
# H9); serve the same chat locally as the "Archive" copy.
mkdir -p "$TMP/www"; cp "$TMP/data/chat/$VID.json" "$TMP/www/chat.json"
(cd "$TMP/www" && exec python3 -m http.server 18742 >/dev/null 2>&1) & SRV=$!
trap 'rm -rf "$TMP"; kill $SRV 2>/dev/null' EXIT
sleep 1
printf '%s' '[{"video_id":"abcdefghijk","chat_url":"http://127.0.0.1:18742/chat.json"}]' \
  > "$TMP/data/recordings.json"
REPO_ROOT="$TMP" CATBOX_USERHASH="" CATBOX_TEST_URL="" CHAT_VERIFY_RETRIES=1 CHAT_VERIFY_SLEEP=0 \
  "$PYTHON_BIN" "$ROOT/scripts/chat/publish-catbox.py" > "$TMP/preserve.log"
grep -q '127.0.0.1:18742/chat.json' "$TMP/data/recordings.json" \
  || { echo 'RED: verified existing chat_url was overwritten'; exit 1; }
if grep -q 'raw.githubusercontent.com' "$TMP/data/recordings.json"; then
  echo 'RED: repo chat_url replaced the verified chat_url'; exit 1
fi

echo 'GREEN: chat Catbox publishing stores links and skips duplicates'
