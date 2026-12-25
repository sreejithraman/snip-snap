#!/bin/bash
# Throwaway. repeat.sh <sha>: runs the removed-store test 500 times and its whole class 100 times, each in a new process.
set -uo pipefail
tree="${RUNNER_TEMP:?}/tree"; log="$RUNNER_TEMP/repeat.log"
[[ -d $tree ]] || git worktree add -q --detach "$tree" "$1"
git -C "$tree" checkout -q --force --detach "$1"
swift build --build-tests --package-path "$tree/Packages/SnipSnapLibrary" > "$log" 2>&1 || { grep error: "$log"; exit 1; }
bundle=$(find -L "$tree/Packages/SnipSnapLibrary/.build/debug" -maxdepth 1 -name '*.xctest' | head -1)
class=SnipSnapPersistenceTests.LibraryReadReuseTests
total=0
for set in "500 $class/testARemovedOrDamagedStoreIsNotAnsweredFromMemory" "100 $class"; do
  read -r times name <<< "$set"; passed=0; failed=0
  for _ in $(seq "$times"); do
    if xcrun xctest -XCTest "$name" "$bundle" > "$log" 2>&1 && grep -qE "Executed [1-9][0-9]* tests?, with 0 failures" "$log"
    then passed=$((passed + 1)); else failed=$((failed + 1)); grep -E "error:|Fatal" "$log" | head -3; fi
  done
  grep Executed "$log" | tail -1
  echo "REPEAT $name passed=$passed failed=$failed"; total=$((total + failed))
done
[[ $total == 0 ]]
