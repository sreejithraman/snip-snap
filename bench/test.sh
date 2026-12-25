#!/bin/bash
# bench/test.sh <side> <round> <test>
set -o pipefail
swift test -c release -Xswiftc -enable-testing -Xswiftc -DDEBUG --skip-build \
  --package-path "$RUNNER_TEMP/$1/Packages/SnipSnapLibrary" --filter "BatchApplyBench/$3" 2>&1 \
  | grep --line-buffered -E "BENCH|error|Executed" | sed -l "s/^BENCH/BENCH side=$1 round=$2/"
