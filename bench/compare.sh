#!/bin/bash
# bench/compare.sh <side>
set -o pipefail
export SWIFT_DETERMINISTIC_HASHING=1 BENCH_OUT="$RUNNER_TEMP/$1.txt"
swift test -c release -Xswiftc -enable-testing -Xswiftc -DDEBUG --skip-build \
  --package-path "$RUNNER_TEMP/$1/Packages/SnipSnapLibrary" --filter "BatchCompare/testCompare" 2>&1 \
  | grep -vE "^\[|^Test Suite" | tail -30
status=$?
echo "COMPARE side=$1 lines=$(wc -l < "$BENCH_OUT") sha=$(shasum -a 256 "$BENCH_OUT" | cut -c1-16)"
exit $status
