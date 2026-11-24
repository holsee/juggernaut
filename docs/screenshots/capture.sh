#!/bin/sh
# Regenerates the V1 and V2 view captures from the fixture runs: text files of every format and
# PNGs of the terminal views and analysis tasks (headless chromium, in the dev image).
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

# V2: the analysis tasks over a temporary store of fixture runs.
MIX_ENV=test mix run --no-start docs/screenshots/capture_v2.exs
shot v2-tasks 1240,5200

# V3: the HTML dashboard of the fixture runs, each page at 1280 and 360 px, light and dark.
MIX_ENV=test mix run --no-start docs/screenshots/capture_v3.exs
page() {
  for theme in light dark; do
    chromium --headless --no-sandbox --disable-gpu --hide-scrollbars --virtual-time-budget=3000 \
      --window-size="1280,$2" --screenshot="$dir/v3-$1-1280-$theme.png" \
      "file://$dir/v3-report.html?theme=$theme#$3" 2>/dev/null
    chromium --headless --no-sandbox --disable-gpu --hide-scrollbars --virtual-time-budget=3000 \
      --window-size="360,$4" --screenshot="$dir/v3-$1-360-$theme.png" \
      "file://$dir/v3-report.html?theme=$theme#$3" 2>/dev/null
  done
}
page overview 1900 overview 4200
page codemap 900 codemap 1500
page inspector 1500 inspector/4be1c09 3400
page tests 1200 tests 2600
page performance 2200 performance 4600
