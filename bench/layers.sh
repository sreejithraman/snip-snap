#!/bin/bash
# Throwaway: every layer's package tests, top layer last.
set -uo pipefail
tree="${RUNNER_TEMP:?}/tree"; failed=0
git worktree add -q --detach "$tree" "$1"
for sha in "$@"; do
  git -C "$tree" checkout -q --detach "$sha"
  log="$RUNNER_TEMP/$sha.log"
  if ! swift build --build-tests --package-path "$tree/Packages/SnipSnapLibrary" > "$log" 2>&1; then
    echo "LAYER $sha DID NOT BUILD"; grep -E "error:" "$log" | sort -u | head -40; failed=1; continue
  fi
  swift test --skip-build --package-path "$tree/Packages/SnipSnapLibrary" > "$log" 2>&1; code=$?
  grep -v CoreData "$log" | grep -E "error:|Fatal|with [0-9]+ test|tests? in .* (passed|failed)|Executed" | cut -c1-500 | tail -60
  echo "LAYER $sha exit=$code"; [[ $code == 0 ]] || failed=1
done
exit $failed
