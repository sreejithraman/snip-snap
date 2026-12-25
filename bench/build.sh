#!/bin/bash
# bench/build.sh <side> <ref>: builds one side in a shared folder and keeps its test bundle.
set -euo pipefail
tree="${RUNNER_TEMP:?}/tree"
[[ -d $tree ]] || git worktree add --detach "$tree" "$2"
git -C "$tree" checkout -q --detach -f "$2"
cp bench/ActionBench.swift "$tree/Packages/SnipSnapLibrary/Tests/SnipSnapCloudTests/"
swift build -c release -Xswiftc -enable-testing -Xswiftc -DDEBUG --build-tests \
  --package-path "$tree/Packages/SnipSnapLibrary" 2>&1 | grep -E "error:|Build" | tail -30
bundle=$(find -L "$tree/Packages/SnipSnapLibrary/.build/release" -maxdepth 1 -name '*.xctest' | head -1)
[[ -n $bundle ]]
cp -R "$bundle" "${RUNNER_TEMP:?}/${1:?}.xctest"
echo "BUILT $1 $(git -C "$tree" rev-parse --short HEAD) $(md5 -q "$bundle"/Contents/MacOS/*)"
