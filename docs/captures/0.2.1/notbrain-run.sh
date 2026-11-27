#!/bin/sh
# notbrain cold core gate on Juggernaut main (0.2.0), outputs to the scratch folder.
OUT="$1"
cd /c/Users/holsee/workspace/bottinszero/notbrain-jugg
CORE="lib/notbrain/card/codec.ex lib/notbrain/apply.ex lib/notbrain/apply/caps.ex lib/notbrain/apply/create.ex lib/notbrain/apply/decision.ex lib/notbrain/apply/provenance.ex lib/notbrain/apply/schema.ex lib/notbrain/apply/supersede.ex lib/notbrain/apply/transition.ex lib/notbrain/protected.ex lib/notbrain/compiler/select.ex lib/notbrain/compiler/pack.ex lib/notbrain/verifier.ex lib/notbrain/identity/self_model/compute.ex lib/notbrain/identity/salience.ex lib/notbrain/nightly/caps.ex lib/notbrain/snapshots/decision.ex"
ok=0
while [ "$ok" -lt 2 ]; do
  n=$(MSYS_NO_PATHCONV=1 docker exec nbdev-db psql -U postgres -tAc "select count(*) from pg_stat_activity" 2>/dev/null)
  echo "$(date -u +%FT%TZ) connections=${n:-full}" >> "$OUT/db-wait.txt"
  if [ -n "$n" ] && [ "$n" -le 50 ]; then ok=$((ok + 1)); else ok=0; fi
  sleep 15
done
bin/dev sh -c "MIX_ENV=dev mix deps.compile juggernaut --force && MIX_ENV=test mix deps.compile juggernaut --force" > "$OUT/depscompile.log" 2>&1
echo "depscompile=$?" >> "$OUT/db-wait.txt"
docker ps --format '{{.Names}} {{.Status}}' > "$OUT/containers.txt"
s=$(date +%s)
{ bin/dev sh -c "rm -rf _build/juggernaut cover/mutation.json cover/mutation-cache.json; exec mix gates.mutation $CORE" 2>&1; echo "$?" > "$OUT/exit.txt"; } \
  | while IFS= read -r line; do printf '%s %s\n' "$(date +%s)" "$line"; done > "$OUT/run.log"
e=$(date +%s)
echo "exit=$(cat "$OUT/exit.txt") wall_secs=$((e - s)) start_epoch=$s end_epoch=$e" > "$OUT/wall.txt"
cp cover/mutation.json "$OUT/mutation.json" 2>/dev/null
cd /c/Users/holsee/workspace/bottinszero/juggernaut && git rev-parse --short HEAD > "$OUT/jugg-head.txt"
