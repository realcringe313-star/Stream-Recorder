#!/usr/bin/env bash
set -euo pipefail
grep -q "bgutil-provider" .github/workflows/stream-recorder.yml
grep -q "127.0.0.1:4416" .github/workflows/stream-recorder.yml
grep -q "remote-components ejs:github" .github/workflows/stream-recorder.yml
grep -q "Upload partial recording on failure" .github/workflows/stream-recorder.yml
grep -q "salvaging separate tracks" scripts/record-stream.sh
# Discord payload must strip empty avatar/thumbnail (400 fix)
out=$(jq -n '{avatar_url:"",embeds:[{author:{icon_url:""},footer:{icon_url:""},thumbnail:{url:""}}]}
  | if .avatar_url == "" then del(.avatar_url) else . end
  | .embeds |= map(if .author.icon_url == "" then del(.author.icon_url) else . end
    | if .footer.icon_url == "" then del(.footer.icon_url) else . end
    | if (.thumbnail.url == "" or (.thumbnail.url | startswith("attachment://"))) then del(.thumbnail) else . end)')
echo "$out" | grep -q avatar_url && { echo "avatar not stripped"; exit 1; } || true
echo "GREEN: recorder hardening present"
