#!/bin/bash
# bench/rounds.sh <side>... Each size gets its own process, so its peak memory is its own.
round=0; failed=0
for side in "$@"; do
  round=$((round + 1))
  for plan in "$LARGE" "$MIDDLE" "$SMALL" "$RECEIVE"; do
    BENCH_PLAN=$plan bash bench/test.sh "$side" "$round" testPlan || { echo "FAILED $side $round $plan"; failed=1; }
  done
done
exit $failed
