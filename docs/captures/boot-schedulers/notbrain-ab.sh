#!/bin/sh
# A/B on notbrain: Juggernaut main (v0.3.0) against perf/boot-schedulers, alternating.
S=/c/Users/holsee/AppData/Local/Temp/claude/e21ec4a12ed08e6b/a779dc71-8de8-49be-93fc-27170647430c/scratchpad/ab
J=/c/Users/holsee/workspace/bottinszero/juggernaut
for i in 1 2; do
  for b in main perf/boot-schedulers; do
    git -C $J switch -q $b
    O=$S/$i-$(echo $b | tr / -); mkdir -p $O
    sh $J/docs/captures/0.2.1/notbrain-run.sh $O
    echo "$i $b $(cat $O/wall.txt) $(grep -h 'phase mutants' $O/run.log | cut -c12-)" >> $S/summary.txt
  done
done
git -C $J switch -q perf/boot-schedulers
