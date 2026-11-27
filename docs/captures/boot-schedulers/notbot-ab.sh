#!/bin/sh
# A/B on notbot's cold core gate: Juggernaut main (v0.3.0) against perf/boot-schedulers.
S=/c/Users/holsee/AppData/Local/Temp/claude/e21ec4a12ed08e6b/a779dc71-8de8-49be-93fc-27170647430c/scratchpad/abbot
J=/c/Users/holsee/workspace/bottinszero/juggernaut
FILES="--files lib/notbot/bots/config.ex --files lib/notbot/router.ex --files lib/notbot/comms/policy.ex --files lib/notbot/commands/authority.ex --files lib/notbot/status.ex --files lib/notbot/approvals/grant.ex --files lib/notbot/prompt/fence.ex --files lib/notbot/engine/claude_code/args.ex --files lib/notbot/engine/claude_code/env.ex --files lib/notbot/engine/claude_code/init_gate.ex"
cd /c/Users/holsee/workspace/bottinszero/notbot-adopt
for i in 1 2; do
  for b in main perf/boot-schedulers; do
    git -C $J switch -q $b
    O=$S/$i-$(echo $b | tr / -); mkdir -p $O
    bin/dev sh -c 'MIX_ENV=dev mix deps.compile juggernaut --force && MIX_ENV=test mix deps.compile juggernaut --force && rm -rf _build/juggernaut' > $O/prep.log 2>&1 </dev/null
    docker ps --format '{{.Names}} {{.Status}}' > $O/containers.txt
    s=$(date +%s)
    bin/dev mix juggernaut --no-server $FILES </dev/null > $O/run.log 2>&1
    echo "$i $b exit=$? wall_secs=$(($(date +%s)-s)) $(grep -h '^Timings' $O/run.log)" >> $S/summary.txt
    bin/dev mix juggernaut.profile > $O/profile.txt 2>&1 </dev/null
  done
done
git -C $J switch -q perf/boot-schedulers
