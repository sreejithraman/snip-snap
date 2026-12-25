#!/bin/bash
# bench/build.sh <side> <ref> [ref to merge]...
set -eo pipefail
side=$1 tree="$RUNNER_TEMP/$1"
git worktree add --detach "$tree" "$2" > /dev/null 2>&1
shift 2
for ref in "$@"; do git -C "$tree" -c user.name=bench -c user.email=bench@localhost merge -q --no-edit "$ref"; done
echo "TREE $side $(git -C "$tree" log -1 --format='%h %s')"
python3 -I bench/inject.py "$tree" "$side"
swift build -c release -Xswiftc -enable-testing -Xswiftc -DDEBUG --build-tests \
  --package-path "$tree/Packages/SnipSnapLibrary" 2>&1 | grep -E "error|Build" | tail -40
