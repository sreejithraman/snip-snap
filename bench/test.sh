#!/bin/bash
# bench/test.sh <side> <test>
set -o pipefail
swift test -c release -Xswiftc -enable-testing -Xswiftc -DDEBUG --skip-build \
  --package-path "$RUNNER_TEMP/$1/Packages/SnipSnapLibrary" --filter "BatchApplyBench/$2" 2>&1 \
  | sed -l "s/^BENCH/BENCH side=$1/"
