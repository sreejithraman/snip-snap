#!/bin/bash
# bench/build.sh <side> <ref>
set -eo pipefail
tree="$RUNNER_TEMP/$1"
git worktree add --detach "$tree" "$2"
python3 -I bench/inject.py "$tree"
cp bench/*.swift "$tree/Packages/SnipSnapLibrary/Tests/SnipSnapCloudTests/"
swift build -c release -Xswiftc -enable-testing -Xswiftc -DDEBUG --build-tests \
  --package-path "$tree/Packages/SnipSnapLibrary" 2>&1 | grep -E "error|warning: unre|Compiling|Build" | tail -40
