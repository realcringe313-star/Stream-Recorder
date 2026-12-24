#!/usr/bin/env bash
set -euo pipefail
# 2026-12-24: ytarchive downloaded the full stream but its final mux failed
# after the stream went private, leaving separate .ts tracks that were
# discarded. Method H must salvage/mux those tracks itself.
grep -q "salvaging separate tracks" scripts/record-stream.sh
grep -q "ffprobe -v error -show_entries stream=codec_type" scripts/record-stream.sh
grep -q "salvage.mp4" scripts/record-stream.sh
echo "GREEN: ytarchive track salvage present"
