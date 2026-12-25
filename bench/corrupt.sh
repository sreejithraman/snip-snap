#!/bin/bash
# bench/corrupt.sh <side>: relaunches after each case that stops the process.
export SWIFT_DETERMINISTIC_HASHING=1 SWIFT_BACKTRACE=enable=no BENCH_OUT="$RUNNER_TEMP/$1-corrupt.txt"
for launch in $(seq 1 160); do
  swift test -c release -Xswiftc -enable-testing -Xswiftc -DDEBUG --skip-build \
    --package-path "$RUNNER_TEMP/$1/Packages/SnipSnapLibrary" --filter "CorruptCompare/testCorrupt" \
    > "$RUNNER_TEMP/$1-corrupt.log" 2>&1
  status=$?
  grep -q "^FINISHED" "$BENCH_OUT" && break
  # A failure that is not a stopped process would loop on the same line.
  grep -hE "Fatal|error:" "$RUNNER_TEMP/$1-corrupt.log" | cut -c1-300 | sort -u | head -3
done
echo "CORRUPT side=$1 launches=$launch status=$status"
exit $status
