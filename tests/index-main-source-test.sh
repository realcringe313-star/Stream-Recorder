#!/usr/bin/env bash
# Public index verdict fields (2026-12-28): data/recordings.json must expose
# main_source (vod|recording) + vod_completeness (ok|partial|invalid|unknown)
# on every entry so halfway checks verify VOD-as-main from the public index
# alone. The live index writer is update-stats.sh (workflow step 12);
# update-links.sh's gallery writer is not called by its entry point, which is
# why main_source never landed before.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$HERE"
FAILURES=0
ok()  { echo "  ✅ $1"; }
bad() { echo "  ❌ $1"; FAILURES=$((FAILURES + 1)); }

echo "── 1: live index writer emits the verdict fields ──"
grep -q 'main_source: (if $main_source' "$ROOT/scripts/update-stats.sh" \
  && ok "update-stats.sh writes main_source" || bad "update-stats.sh main_source missing"
grep -q 'vod_completeness: (if $vod_completeness' "$ROOT/scripts/update-stats.sh" \
  && ok "update-stats.sh writes vod_completeness" || bad "update-stats.sh vod_completeness missing"
grep -q 'case "${MAIN_SOURCE:-}" in vod|recording)' "$ROOT/scripts/update-stats.sh" \
  && ok "only a valid explicit MAIN_SOURCE is written (re-run preserves verdict)" \
  || bad "MAIN_SOURCE validation missing"
grep -q 'vod_completeness: (if $vodcomp' "$ROOT/scripts/update-links.sh" \
  && ok "update-links.sh schema consistent (main_source + vod_completeness)" \
  || bad "update-links.sh vod_completeness missing"

echo "── 2: merge defaults + idempotency (jq, same expression as update-stats) ──"
MERGE='
  ($e | with_entries(select(.value != "" and .value != null and .value != 0))) as $patch
  | map(if .video_id == $e.video_id then . * $patch else . end)
  | if any(.[]; .video_id == $e.video_id) then . else [$e] + . end
  | map(
      (if .main_source then . else . + {main_source: "recording"} end)
      | (if .vod_completeness then . else . + {vod_completeness: "unknown"} end)
    )'
EXISTING='[{"video_id":"old1","title":"Old"},{"video_id":"ctSqsxM_yDo","main_source":"recording","vod_completeness":"ok"}]'
# New VOD-main entry lands with its verdict; old row gains defaults.
OUT=$(echo "$EXISTING" | jq --argjson e '{"video_id":"new1","main_source":"vod","vod_completeness":"ok"}' "$MERGE")
[[ "$(echo "$OUT" | jq -r '.[]|select(.video_id=="new1")|.main_source+"/"+.vod_completeness')" == "vod/ok" ]] \
  && ok "new VOD-main entry: main_source=vod vod_completeness=ok" || bad "new entry verdict wrong: $OUT"
[[ "$(echo "$OUT" | jq -r '.[]|select(.video_id=="old1")|.main_source+"/"+.vod_completeness')" == "recording/unknown" ]] \
  && ok "legacy row defaults recording/unknown (not falsified)" || bad "legacy defaults wrong: $OUT"
# Re-run with verdict env unset (nulls stripped from patch) preserves stored vod.
OUT2=$(echo "$OUT" | jq --argjson e '{"video_id":"new1","main_source":null,"vod_completeness":null,"title":"Retitle"}' "$MERGE")
[[ "$(echo "$OUT2" | jq -r '.[]|select(.video_id=="new1")|.main_source+"/"+.vod_completeness')" == "vod/ok" ]] \
  && ok "idempotent re-run without env preserves vod/ok" || bad "re-run clobbered verdict: $OUT2"
[[ "$(echo "$OUT2" | jq 'length')" == "3" ]] \
  && ok "merge keyed by video_id, no duplicates" || bad "merge duplicated rows"

echo "── 3: committed index exposes fields on every entry ──"
jq -e 'type=="array" and length>0 and all(.[]; (.main_source=="vod" or .main_source=="recording")
  and (.vod_completeness|IN("ok","partial","invalid","unknown")))' \
  "$ROOT/data/recordings.json" >/dev/null \
  && ok "all recordings.json entries have valid main_source + vod_completeness" \
  || bad "recordings.json entries missing/invalid verdict fields"
# ctSqsxM_yDo predates VOD-as-main: uploads were the recording, real VOD
# complete in the MEGA collection only. Must stay recording/ok, never vod.
[[ "$(jq -r '.[]|select(.video_id=="ctSqsxM_yDo")|.main_source+"/"+.vod_completeness' "$ROOT/data/recordings.json")" == "recording/ok" ]] \
  && ok "ctSqsxM_yDo backfilled accurately recording/ok" || bad "ctSqsxM_yDo backfill wrong"

echo "── 4: chat_url set whenever chat archived (2026-12-30) ──"
grep -q 'chat_url="${RECORD_CHAT_ARCHIVE:-}"' "$ROOT/scripts/update-stats.sh" \
  && ok "update-stats falls back to RECORD_CHAT_ARCHIVE" || bad "RECORD_CHAT_ARCHIVE fallback missing"
grep -q 'RECORD_CHAT_REPO' "$ROOT/scripts/update-stats.sh" \
  && ok "update-stats falls back to repo chat copy" || bad "RECORD_CHAT_REPO fallback missing"
grep -q 'any(.files\[\]?; .name == "chat.json")' "$ROOT/scripts/update-stats.sh" \
  && ok "update-stats verifies chat.json in Archive metadata before linking" \
  || bad "Archive metadata chat.json check missing"
grep -q 'ensure_chat_urls' "$ROOT/scripts/chat/publish-catbox.py" \
  && ok "chat-archiver publisher backfills chat_url from repo copy" \
  || bad "publish-catbox chat_url backfill missing"

echo ""
if (( FAILURES == 0 )); then echo "✅ index-main-source: all checks passed"; exit 0; fi
echo "❌ index-main-source: $FAILURES failure(s)"; exit 1
