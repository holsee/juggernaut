#!/bin/sh
# notcomputer cold core gate, Juggernaut feat/lasting-servers (00492a3): two runs without
# lasting_servers (b1, b2), then two with it (a1, a2), alternating b a b a.
S=/c/Users/holsee/AppData/Local/Temp/claude/e21ec4a12ed08e6b/a779dc71-8de8-49be-93fc-27170647430c/scratchpad/lasting
cd /c/Users/holsee/workspace/bottinszero/notcomputer-adopt
waitdb() { ok=0; while [ "$ok" -lt 2 ]; do n=$(MSYS_NO_PATHCONV=1 docker exec nbdev-db psql -U postgres -tAc "select count(*) from pg_stat_activity" 2>/dev/null); echo "$(date -u +%FT%TZ) connections=${n:-none}" >> "$1/db-wait.txt"; if [ -z "$n" ] || [ "$n" -le 50 ]; then ok=$((ok+1)); else ok=0; fi; sleep 5; done; docker ps --format '{{.Names}} {{.Status}}' > "$1/containers.txt"; }
stamp() { while IFS= read -r line; do printf '%s %s\n' "$(date +%s)" "$line"; done; }
bin/dev sh -c 'MIX_ENV=dev mix deps.compile juggernaut --force && MIX_ENV=test mix deps.compile juggernaut --force' > $S/prep.log 2>&1 </dev/null
for r in b1 a1 b2 a2; do
  O=$S/$r; mkdir -p $O
  case $r in b*) cp $S/before.juggernaut.exs .juggernaut.exs ;; a*) cp $S/after.juggernaut.exs .juggernaut.exs ;; esac
  waitdb $O
  s=$(date +%s)
  { bin/dev sh -c 'rm -rf _build/juggernaut cover/mutation.json cover/mutation-cache.json; exec mix gates.mutation lib/notcomputer/computers/lifecycle.ex lib/notcomputer/control/arbiter.ex lib/notcomputer/viewer/rfb_filter.ex lib/notcomputer/files/path_policy.ex lib/notcomputer/network/rules.ex lib/notcomputer/audit/chain.ex lib/notcomputer/usage/meter.ex lib/notcomputer/usage/ledger.ex lib/notcomputer/accounts/policy.ex lib/notcomputer/agents/browser_url.ex' </dev/null 2>&1; echo $? > $O/exit.txt; } | stamp > $O/run.log
  echo "exit=$(cat $O/exit.txt) wall_secs=$(($(date +%s)-s))" > $O/wall.txt
  cp cover/mutation.json $O/mutation.json 2>/dev/null
  bin/dev mix juggernaut.profile > $O/profile.txt 2>&1 </dev/null
done
cp $S/after.juggernaut.exs .juggernaut.exs
for r in b1 a1 b2 a2; do echo "$r $(cat $S/$r/wall.txt) recycles=$(grep -c recycled $S/$r/run.log)"; done
