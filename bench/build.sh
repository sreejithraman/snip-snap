#!/bin/bash
# bench/build.sh <main|merge> <ref>
set -eo pipefail
tree="$RUNNER_TEMP/$1"
git worktree add --detach "$tree" "$2" > /dev/null 2>&1
python3 -I bench/inject.py "$tree" "$1"
cp bench/BatchApplyBench.swift "$tree/Packages/SnipSnapLibrary/Tests/SnipSnapCloudTests/"
swift build -c release -Xswiftc -enable-testing -Xswiftc -DDEBUG --build-tests \
  --package-path "$tree/Packages/SnipSnapLibrary" 2>&1 | grep -E "error|Compiling|Build" | grep -vE "^\[" | tail -60
