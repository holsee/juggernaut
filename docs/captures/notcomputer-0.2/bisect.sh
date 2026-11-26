#!/bin/sh
# Probe-stage A/B on notcomputer-prove for each Juggernaut ref given: compile, then the cold gate run.
S=/c/Users/holsee/AppData/Local/Temp/claude/e21ec4a12ed08e6b/a779dc71-8de8-49be-93fc-27170647430c/scratchpad
cd /c/Users/holsee/workspace/bottinszero/notcomputer-prove || exit 1
export JUGG_DIR=$S/jgmain
F="lib/notcomputer/computers/lifecycle.ex lib/notcomputer/control/arbiter.ex lib/notcomputer/viewer/rfb_filter.ex lib/notcomputer/files/path_policy.ex lib/notcomputer/network/rules.ex lib/notcomputer/audit/chain.ex lib/notcomputer/usage/meter.ex lib/notcomputer/usage/ledger.ex lib/notcomputer/accounts/policy.ex lib/notcomputer/agents/browser_url.ex"
A=""; for f in $F; do A="$A --files $f"; done
for ref in "$@"; do
  git -C $JUGG_DIR checkout -q "$ref" || { echo "$ref: checkout failed"; continue; }
  sha=$(git -C $JUGG_DIR rev-parse --short HEAD)
  find $JUGG_DIR/lib $JUGG_DIR/mix.exs -type f -exec touch -d "-1 hour" {} +
  bin/dev sh -c "rm -rf _build/test/lib/juggernaut" </dev/null
  MIX_ENV=test bin/dev mix compile </dev/null >/dev/null 2>&1 || MIX_ENV=test bin/dev mix compile </dev/null >/dev/null 2>&1 || { echo "$ref $sha: compile failed"; continue; }
  log=$S/r9/nc/bisect-$(echo $ref | tr '/' '_').log
  s=$(date +%s)
  bin/dev sh -c "MIX_ENV=test mix compile >/dev/null 2>&1 || MIX_ENV=test mix compile >/dev/null 2>&1; rm -rf _build/juggernaut; mix juggernaut --lane gate --strict-ignores --no-server $A" </dev/null > $log 2>&1
  rc=$?
  echo "$ref $sha rc=$rc wall=$(( $(date +%s)-s )) $(grep -o 'probe failed on [^ ]*' $log | head -1) $(grep -E '^Mutants' $log)"
done
