#!/bin/sh
# Cold core gates on Juggernaut perf/lazy-boot-files (5d2ae15), one project at a time.
S=/c/Users/holsee/AppData/Local/Temp/claude/e21ec4a12ed08e6b/a779dc71-8de8-49be-93fc-27170647430c/scratchpad/lazy
B=/c/Users/holsee/workspace/bottinszero
waitdb() { ok=0; while [ "$ok" -lt 2 ]; do n=$(MSYS_NO_PATHCONV=1 docker exec nbdev-db psql -U postgres -tAc "select count(*) from pg_stat_activity" 2>/dev/null); echo "$(date -u +%FT%TZ) connections=${n:-full}" >> "$1/db-wait.txt"; if [ -n "$n" ] && [ "$n" -le 50 ]; then ok=$((ok+1)); else ok=0; fi; sleep 15; done; docker ps --format '{{.Names}} {{.Status}}' > "$1/containers.txt"; }
stamp() { while IFS= read -r line; do printf '%s %s\n' "$(date +%s)" "$line"; done; }

# notbot
O=$S/notbot; mkdir -p $O; cd $B/notbot-adopt
waitdb $O
bin/dev sh -c 'MIX_ENV=dev mix deps.compile juggernaut --force && MIX_ENV=test mix deps.compile juggernaut --force && rm -rf _build/juggernaut' > $O/prep.log 2>&1 </dev/null
FILES="--files lib/notbot/bots/config.ex --files lib/notbot/router.ex --files lib/notbot/comms/policy.ex --files lib/notbot/commands/authority.ex --files lib/notbot/status.ex --files lib/notbot/approvals/grant.ex --files lib/notbot/prompt/fence.ex --files lib/notbot/engine/claude_code/args.ex --files lib/notbot/engine/claude_code/env.ex --files lib/notbot/engine/claude_code/init_gate.ex"
s=$(date +%s)
{ bin/dev mix juggernaut --no-server $FILES </dev/null 2>&1; echo $? > $O/exit.txt; } | stamp > $O/run.log
echo "exit=$(cat $O/exit.txt) wall_secs=$(($(date +%s)-s))" > $O/wall.txt
bin/dev mix juggernaut.profile > $O/profile.txt 2>&1 </dev/null

# notcomputer v0.6.1
O=$S/notcomputer; mkdir -p $O; cd $B/notcomputer-adopt
waitdb $O
bin/dev sh -c 'MIX_ENV=dev mix deps.compile juggernaut --force && MIX_ENV=test mix deps.compile juggernaut --force' > $O/prep.log 2>&1 </dev/null
s=$(date +%s)
{ bin/dev sh -c 'rm -rf _build/juggernaut cover/mutation.json cover/mutation-cache.json; exec mix gates.mutation lib/notcomputer/computers/lifecycle.ex lib/notcomputer/control/arbiter.ex lib/notcomputer/viewer/rfb_filter.ex lib/notcomputer/files/path_policy.ex lib/notcomputer/network/rules.ex lib/notcomputer/audit/chain.ex lib/notcomputer/usage/meter.ex lib/notcomputer/usage/ledger.ex lib/notcomputer/accounts/policy.ex lib/notcomputer/agents/browser_url.ex' </dev/null 2>&1; echo $? > $O/exit.txt; } | stamp > $O/run.log
echo "exit=$(cat $O/exit.txt) wall_secs=$(($(date +%s)-s))" > $O/wall.txt

# notbrain
O=$S/notbrain; mkdir -p $O
sh /c/Users/holsee/workspace/bottinszero/juggernaut/docs/captures/0.2.1/notbrain-run.sh $O
for p in notbot notcomputer notbrain; do echo "$p $(cat $S/$p/wall.txt)"; done
