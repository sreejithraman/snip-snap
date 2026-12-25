#!/bin/bash
# bench/build.sh <side> <ref>
set -eo pipefail
tree="$RUNNER_TEMP/$1"; tests="$tree/Packages/SnipSnapLibrary/Tests"
git worktree add --detach "$tree" "$2"
python3 -I bench/inject.py "$tree"
cp bench/BatchApplyBench.swift "$tests/SnipSnapCloudTests/"
cp bench/BatchCompare.swift bench/StoreDump.swift "$tests/SnipSnapPersistenceTests/"
swift build -c release -Xswiftc -enable-testing -Xswiftc -DDEBUG --build-tests \
  --package-path "$tree/Packages/SnipSnapLibrary" 2>&1 | grep -E "error|Build" | tail -60
