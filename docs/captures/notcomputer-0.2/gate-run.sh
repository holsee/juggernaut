#!/bin/sh
# Cold Juggernaut gate on notcomputer's 10 core files: notcomputer-jugg/jugg-proof/recheck/run.sh with
# the integration Juggernaut mounted. Output to $O.
S=/c/Users/holsee/AppData/Local/Temp/claude/e21ec4a12ed08e6b/a779dc71-8de8-49be-93fc-27170647430c/scratchpad
O=$S/r9/nc; mkdir -p $O
export JUGG_DIR=/c/Users/holsee/workspace/bottinszero/jg-wt-integrate
cd /c/Users/holsee/workspace/bottinszero/notcomputer-prove || exit 1
typeperf "\Processor(_Total)\% Processor Time" -si 10 -o $O/cpu.csv -y >/dev/null 2>&1 & tp=$!
date -u +%Y-%m-%dT%H:%M:%SZ > $O/start.txt
git -C $JUGG_DIR rev-parse --short HEAD > $O/juggernaut-sha.txt; git rev-parse --short HEAD > $O/notcomputer-sha.txt
s=$(date +%s)
{ bin/dev sh -c 'rm -rf _build/juggernaut cover/mutation.json cover/mutation-cache.json; exec mix gates.mutation lib/notcomputer/computers/lifecycle.ex lib/notcomputer/control/arbiter.ex lib/notcomputer/viewer/rfb_filter.ex lib/notcomputer/files/path_policy.ex lib/notcomputer/network/rules.ex lib/notcomputer/audit/chain.ex lib/notcomputer/usage/meter.ex lib/notcomputer/usage/ledger.ex lib/notcomputer/accounts/policy.ex lib/notcomputer/agents/browser_url.ex' 2>&1 </dev/null; echo "$?" > $O/exit.txt; } \
  | while IFS= read -r line; do printf '%s %s\n' "$(date +%s)" "$line"; done > $O/run.log
e=$(date +%s)
echo "exit=$(cat $O/exit.txt) wall_secs=$((e - s)) start_epoch=$s end_epoch=$e" > $O/wall.txt
kill $tp 2>/dev/null
echo nc done
