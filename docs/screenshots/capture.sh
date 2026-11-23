#!/bin/sh
# Regenerates the V1 view captures from the fixture run: text files of every format and
# PNGs of the terminal views (headless chromium, in the dev image).
# Usage: bin/dev sh docs/screenshots/capture.sh
set -eu
cd "$(dirname "$0")/../.."
dir=$(pwd)/docs/screenshots

MIX_ENV=test mix run --no-start docs/screenshots/capture.exs

shot() {
  chromium --headless --no-sandbox --disable-gpu --hide-scrollbars \
    --window-size="$2" --screenshot="$dir/$1.png" "file://$dir/$1.html" 2>/dev/null
}

shot terminal 1240,2240
shot live-progress 1240,560
