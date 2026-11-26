#!/bin/sh
# Records real runs of the genserver_app fixture and regenerates every capture from them:
# text files of each format and analysis task, and PNGs of the terminal views, the
# analysis tasks and the HTML dashboard (headless chromium, in the dev image).
# Usage: bin/dev sh docs/screenshots/capture.sh
set -eu
cd "$(dirname "$0")/../.."
dir=$(pwd)/docs/screenshots

MIX_ENV=test mix run --no-start docs/screenshots/capture.exs

shot() {
  chromium --headless --no-sandbox --disable-gpu --hide-scrollbars \
    --window-size="$2" --screenshot="$dir/$1.png" "file://$dir/$1.html" 2>/dev/null
}

shot terminal 1240,2600
shot live-progress 1240,700
shot v2-tasks 1240,5200

# The dashboard, each page at 1280 and 360 px, light and dark; the inspector opens on a
# survivor of the run.
id=$(cat "$dir/inspector-id.txt")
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
page codemap 1100 codemap 1800
page inspector 1700 "inspector/$id" 2600
page tests 1200 tests 2600
page performance 2200 performance 4600
